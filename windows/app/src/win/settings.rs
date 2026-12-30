//! What the application remembers between runs, in `%APPDATA%\QuietDesk\settings.json`. Pairing codes
//! are stored encrypted for the current Windows account (DPAPI).

use super::account::Membership;
use super::localization::Message as L;
use super::util::failed;
use quietdesk_core::PairingKey;
use quietdesk_core::account::{AccountCredential, account_address, parse_account_address};
use quietdesk_core::error::{DeskError, Result};
use quietdesk_core::keymap::{MacModifierMapping, PcModifierMapping};
use quietdesk_core::messages::StreamSettings;
use quietdesk_core::tls::CredentialScope;
use quietdesk_core::update::rollout::Channel as UpdateChannel;
use serde::{Deserialize, Serialize};
use std::cell::RefCell;
use std::io::{self, Read, Write};
use std::os::windows::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use uuid::Uuid;
use windows::Win32::Foundation::{HLOCAL, LocalFree};
use windows::Win32::Security::Cryptography::{CRYPT_INTEGER_BLOB, CRYPTPROTECT_LOCAL_MACHINE, CRYPTPROTECT_UI_FORBIDDEN, CryptProtectData, CryptUnprotectData};
use windows::Win32::Storage::FileSystem::{MOVEFILE_WRITE_THROUGH, MoveFileExW};
use windows::core::PCWSTR;

/// The most this PC encodes for a viewer: longest edge, frames per second, megabits per second.
pub const QUALITY_LIMITS: [(&str, StreamSettings); 4] = [
    ("流畅（1920 / 60 fps / 20 Mbps）", StreamSettings::new(1920, 60, 20)),
    ("均衡（2560 / 60 fps / 30 Mbps）", StreamSettings::new(2560, 60, 30)),
    ("高清（3840 / 60 fps / 60 Mbps）", StreamSettings::new(3840, 60, 60)),
    ("原画（原分辨率 / 60 fps / 100 Mbps）", StreamSettings::new(StreamSettings::NATIVE_LONGEST_EDGE, 60, 100)),
];

/// What this PC asks a host for.
pub(super) const VIEWER_QUALITIES: [(L, StreamSettings); 4] = [
    (L::quality_economy, StreamSettings::new(1280, 30, 3)),
    (L::quality_smooth, StreamSettings::new(1920, 30, 8)),
    (L::quality_balanced, StreamSettings::new(1920, 60, 12)),
    (L::quality_hd, StreamSettings::new(2560, 60, 20)),
];

pub(super) const SESSION_QUALITY_PRESETS: [(L, StreamSettings, &str); 3] = [
    (L::quality_office, StreamSettings::new(2560, 30, 12), "clearOffice"),
    (L::quality_refresh, StreamSettings::new(1920, 120, 30), "highRefresh"),
    (L::quality_original, StreamSettings::new(StreamSettings::NATIVE_LONGEST_EDGE, 60, 80), "original"),
];

pub(super) const PROFESSIONAL_QUALITY: [(L, quietdesk_core::viewer::VideoScenario); 3] = [
    (L::scenario_office, quietdesk_core::viewer::VideoScenario::ClearOffice),
    (L::scenario_motion, quietdesk_core::viewer::VideoScenario::HighRefresh),
    (L::scenario_gradient, quietdesk_core::viewer::VideoScenario::DesignGradient),
];

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Connection {
    pub address: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) details: Option<DeviceDetails>,
    #[serde(default, rename = "videoPresetID", skip_serializing_if = "Option::is_none")]
    pub video_preset_id: Option<String>,
    pub port: u16,
    pub name: String,
    #[serde(rename = "deviceID", default, skip_serializing_if = "Option::is_none")]
    pub device_id: Option<Uuid>,
    /// The pairing code, protected for this account.
    pub code: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) id_trust: Option<SavedIdTrust>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) synced_relay: Option<super::account_synced_relay::Reference>,
}

#[derive(Clone, Deserialize, Serialize, PartialEq)]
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

#[derive(Clone, Debug, Default, Deserialize, Serialize, PartialEq)]
#[serde(default, rename_all = "camelCase")]
pub(super) struct DeviceDetails {
    pub alias: Option<String>,
    pub favorite: bool,
    pub connections: Vec<i64>,
    pub wake: Option<(String, String)>,
}

impl Connection {
    pub(super) fn display_name(&self) -> &str {
        self.details.as_ref().and_then(|details| details.alias.as_deref()).unwrap_or(&self.name)
    }

    pub(super) fn remember_visit(&mut self, now: i64) {
        let details = self.details.get_or_insert_default();
        if details.connections.first() != Some(&now) {
            details.connections.insert(0, now);
        }
        details.connections.truncate(8);
    }

    fn inherit_details(&mut self, previous: &Self) {
        if self.details.is_none() {
            self.details.clone_from(&previous.details);
        }
    }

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
        "地址直连"
    }
}

fn default_true() -> bool {
    true
}

/// Settings can roam, but permission to resume sharing belongs to one PC and, for account-only sharing, one membership.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(super) struct LoginSharing {
    pub device: Uuid,
    pub account: Option<Membership>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Settings {
    #[serde(skip_serializing_if = "String::is_empty")]
    pub language: String,
    pub port: u16,
    /// This PC's pairing code, protected for this account.
    pub host_code: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(super) login_sharing: Option<LoginSharing>,
    #[serde(skip_serializing_if = "std::collections::BTreeMap::is_empty")]
    pub(super) share_passwords: super::share_password::Passwords,
    pub allow_control: bool,
    pub clipboard: bool,
    pub quality_limit: usize,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub quality_limit_chosen: bool,
    pub shared_display: Option<u32>,
    pub viewer_quality: usize,
    pub auto_reconnect: bool,
    pub caps_forwarding: bool,
    #[serde(default = "default_true")]
    pub auto_check_updates: bool,
    pub update_channel: UpdateChannel,
    #[serde(default)]
    pub auto_install_updates: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub skipped_update_version: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub skipped_beta_update_version: Option<String>,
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
    #[serde(default = "default_true")]
    pub show_network_hud: bool,
    #[serde(default)]
    pub auto_share: bool,
    #[serde(default = "default_true")]
    pub prevent_sleep_on_external_power: bool,
    #[serde(default)]
    pub default_view_only: bool,
    #[serde(default)]
    pub privacy_curtain: bool,
    #[serde(default)]
    pub lock_on_disconnect: bool,
    #[serde(default = "default_true")]
    pub forward_system_shortcuts: bool,
    #[serde(default = "default_true")]
    pub prefer_lan_direct: bool,
    #[serde(default)]
    pub shortcuts: crate::shortcuts::ShortcutSettings,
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
            login_sharing: None,
            share_passwords: Default::default(),
            allow_control: true,
            clipboard: true,
            quality_limit: 3,
            quality_limit_chosen: false,
            shared_display: None,
            viewer_quality: 2,
            auto_reconnect: true,
            caps_forwarding: false,
            auto_check_updates: true,
            update_channel: Default::default(),
            auto_install_updates: false,
            skipped_update_version: None,
            skipped_beta_update_version: None,
            last_update_check: None,
            last_failed_update_check: None,
            mac_modifiers: MacModifierMapping::default(),
            pc_modifiers: PcModifierMapping::default(),
            account_storage_key: None,
            account_configured: false,
            synced_relay_enabled: false,
            outbound_proxies: Default::default(),
            show_network_hud: true,
            auto_share: false,
            prevent_sleep_on_external_power: true,
            default_view_only: false,
            privacy_curtain: false,
            lock_on_disconnect: false,
            forward_system_shortcuts: true,
            prefer_lan_direct: true,
            shortcuts: Default::default(),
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
fn identity_directory() -> Option<PathBuf> {
    let directory = PathBuf::from(std::env::var_os("LOCALAPPDATA")?);
    directory.is_absolute().then(|| directory.join("QuietDesk"))
}

pub fn local_device_id() -> Option<Uuid> {
    load_device_id(&identity_directory()?).map_err(|error| log::warn!("local device identity unavailable: {error}")).ok()
}

/// Rechecking consent must never provision a new identity.
pub(super) fn existing_device_id() -> Option<Uuid> {
    read_device_id(&identity_directory()?.join(IDENTITY_FILE)).ok()
}

impl Settings {
    pub(super) fn skipped_version(&self, channel: UpdateChannel) -> Option<&str> {
        match channel {
            UpdateChannel::Stable => self.skipped_update_version.as_deref(),
            UpdateChannel::Beta => self.skipped_beta_update_version.as_deref(),
        }
    }

    pub(super) fn skip_version(&mut self, channel: UpdateChannel, version: String) {
        match channel {
            UpdateChannel::Stable => self.skipped_update_version = Some(version),
            UpdateChannel::Beta => self.skipped_beta_update_version = Some(version),
        }
    }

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

    pub fn quality_limit_index(&self) -> usize {
        // Older versions persisted 1 even when the user never touched the menu.
        if !self.quality_limit_chosen && self.quality_limit == 1 { 3 } else { self.quality_limit.min(QUALITY_LIMITS.len() - 1) }
    }

    pub fn preferred_host_quality(&self) -> StreamSettings {
        StreamSettings::new(2560, 60, 30).limited_to(&self.quality_limit())
    }

    pub fn quality_limit(&self) -> StreamSettings {
        QUALITY_LIMITS[self.quality_limit_index()].1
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
            for previous in &self.connections {
                if parse_account_address(&previous.address).ok().flatten() == Some(nid)
                    && previous.device_id.is_some()
                    && previous.device_id == connection.device_id
                {
                    connection.inherit_details(previous);
                    break;
                }
            }
            connection.remember_visit(super::account::unix_time());
            self.connections.retain(|known| parse_account_address(&known.address).ok().flatten() != Some(nid));
            self.connections.insert(0, connection);
            self.connections.truncate(12);
            return;
        }
        if let Some(reference) = connection.synced_relay.clone() {
            connection.address = reference.label();
            let key = connection.pairing_key();
            self.connections.retain(|known| {
                if known.synced_relay.as_ref() != Some(&reference) {
                    return true;
                }
                if known.device_id == connection.device_id && key.as_ref().is_some_and(|key| known.pairing_key().as_ref() == Some(key)) {
                    connection.inherit_details(known);
                    if connection.video_preset_id.is_none() {
                        connection.video_preset_id.clone_from(&known.video_preset_id);
                    }
                    return false;
                }
                known.video_preset_id.is_some()
            });
            connection.remember_visit(super::account::unix_time());
            self.connections.insert(0, connection);
            self.connections.truncate(12);
            return;
        }
        let key = connection.pairing_key();
        let advertised = connection.device_id;
        self.connections.retain(|known| {
            if known.synced_relay.is_some() {
                return true;
            }
            let endpoint = known.port == connection.port && known.address.eq_ignore_ascii_case(&connection.address);
            let same_id = advertised.is_some() && known.device_id == advertised;
            if !same_id && !endpoint {
                return true;
            }
            let same_key = key.as_ref().is_some_and(|key| known.pairing_key().as_ref() == Some(key));
            if endpoint && connection.device_id.is_none() && same_key {
                connection.device_id = known.device_id;
            }
            if same_key && known.device_id == connection.device_id {
                connection.inherit_details(known);
                if connection.video_preset_id.is_none() {
                    connection.video_preset_id.clone_from(&known.video_preset_id);
                }
            } else if known.video_preset_id.is_some() {
                // A replaced address can still belong to a different saved device.
                return true;
            }
            !endpoint && !(same_id && same_key)
        });
        connection.remember_visit(super::account::unix_time());
        self.connections.insert(0, connection);
        self.connections.truncate(12);
    }
}

unsafe fn transform(input: &[u8], protect: bool) -> windows::core::Result<Vec<u8>> {
    unsafe {
        let source = CRYPT_INTEGER_BLOB { cbData: input.len() as u32, pbData: input.as_ptr().cast_mut() };
        let mut output = CRYPT_INTEGER_BLOB::default();
        if protect {
            // The machine profile is written by an administrator and read by SYSTEM.
            // Its directory is closed to everyone else, so the machine scope adds no reader.
            let scope = if super::unattended::machine_profile() { CRYPTPROTECT_LOCAL_MACHINE } else { 0 };
            CryptProtectData(&source, None, None, None, None, CRYPTPROTECT_UI_FORBIDDEN | scope, &mut output)?;
        } else {
            CryptUnprotectData(&source, None, None, None, None, CRYPTPROTECT_UI_FORBIDDEN, &mut output)?;
        }
        let bytes = std::slice::from_raw_parts(output.pbData, output.cbData as usize).to_vec();
        LocalFree(Some(HLOCAL(output.pbData.cast())));
        Ok(bytes)
    }
}

pub(super) fn protect_bytes(bytes: &[u8], purpose: &str) -> Result<String> {
    let protected = unsafe { transform(bytes, true) }.map_err(failed(purpose))?;
    Ok(protected.iter().map(|byte| format!("{byte:02x}")).collect())
}

pub(super) fn unprotect_bytes(stored: &str) -> Option<Vec<u8>> {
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

    #[test]
    fn host_quality_migrates_only_the_unmarked_balanced_default() {
        let balanced = StreamSettings::new(2560, 60, 30);
        for settings in [Settings::default(), serde_json::from_str(r#"{"qualityLimit":1}"#).unwrap()] {
            assert_eq!(settings.quality_limit_index(), 3);
            assert_eq!(settings.quality_limit(), StreamSettings::new(8192, 60, 100));
            assert_eq!(settings.preferred_host_quality(), balanced);
            assert!(serde_json::to_value(settings).unwrap().get("qualityLimitChosen").is_none());
        }
        for index in [0, 2] {
            let settings: Settings = serde_json::from_value(serde_json::json!({"qualityLimit":index})).unwrap();
            assert_eq!(settings.quality_limit_index(), index);
            assert_eq!(settings.preferred_host_quality(), if index == 0 { StreamSettings::new(1920, 60, 20) } else { balanced });
        }
        let settings = Settings { quality_limit: 1, quality_limit_chosen: true, ..Default::default() };
        let saved = serde_json::to_value(settings).unwrap();
        assert_eq!(saved["qualityLimitChosen"], true);
        let loaded: Settings = serde_json::from_value(saved).unwrap();
        assert_eq!(loaded.quality_limit(), balanced);
    }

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
            details: None,
            video_preset_id: None,
            address: address.into(),
            port: 5908,
            name: "测试".into(),
            device_id: id,
            code: protect(&pairing.code()).unwrap(),
            id_trust: None,
            synced_relay: None,
        }
    }

    #[test]
    fn history_and_wake_preferences_only_follow_the_authenticated_device() {
        let mut settings = Settings::default();
        let id = Some(Uuid::new_v4());
        let mut saved = connection("host.example", id, 1);
        for time in 1..=20 {
            saved.remember_visit(time);
        }
        let details = saved.details.as_mut().unwrap();
        assert_eq!(details.connections, (13..=20).rev().collect::<Vec<_>>());
        details.alias = Some("alias".into());
        details.wake = Some(("local".into(), "02:01:02:03:04:05".into()));
        settings.connections.push(saved);
        settings.remember(connection("host.example", id, 1));
        assert_eq!(settings.connections[0].display_name(), "alias");
        settings.remember(connection("host.example", id, 2));
        let latest = settings.connections[0].details.as_ref().unwrap();
        assert!(latest.alias.is_none() && latest.wake.is_none());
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
            connection("old-address.example", id, 1),
            connection("copied-id.example", id, 2),
            connection("different-id.example", Some(Uuid::new_v4()), 1),
        ]);
        let mut unreadable = connection("unreadable.example", id, 1);
        unreadable.code = "damaged".into();
        settings.connections.push(unreadable);
        settings.remember(connection("new.example", id, 1));
        let addresses: Vec<_> = settings.connections.iter().map(|c| c.address.as_str()).collect();
        assert_eq!(addresses, ["new.example", "copied-id.example", "different-id.example", "unreadable.example"]);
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
    fn external_power_sleep_prevention_defaults_on_and_persists_opt_out() {
        assert!(Settings::default().prevent_sleep_on_external_power);
        let directory = TemporaryDirectory::new();
        let path = directory.0.join("settings.json");
        std::fs::write(&path, r#"{"port":49123}"#).unwrap();
        let mut settings = Settings::load_from(&path);
        assert_eq!(settings.port, 49123);
        assert!(settings.prevent_sleep_on_external_power);
        settings.prevent_sleep_on_external_power = false;
        settings.save_to(&path).unwrap();
        let json: serde_json::Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
        assert_eq!(json["preventSleepOnExternalPower"], false);
        assert!(!Settings::load_from(&path).prevent_sleep_on_external_power);
    }

    #[test]
    fn older_settings_enable_reconnect_and_keep_saved_connections() {
        let json = r#"{"port":49123,"hostCode":"test-host","connections":[{"address":"example.invalid","port":49124,"name":"测试电脑","code":"test-code"}]}"#;
        let mut settings: Settings = serde_json::from_str(json).unwrap();
        assert!(settings.login_sharing.is_none());
        assert!(settings.auto_reconnect);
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
    }

    #[test]
    fn login_sharing_is_saved_and_explicit_stop_removes_it_even_after_an_unrelated_save() {
        let directory = TemporaryDirectory::new();
        let path = directory.0.join("settings.json");
        let mut settings = Settings::load_from(&path);
        settings.login_sharing = Some(LoginSharing { device: Uuid::new_v4(), account: None });
        settings.save_to(&path).unwrap();
        let mut other = Settings::load_from(&path);
        assert_eq!(other.login_sharing, settings.login_sharing);
        settings.login_sharing = None;
        settings.save_to(&path).unwrap();
        other.clipboard = false;
        other.save_to(&path).unwrap();
        assert!(Settings::load_from(&path).login_sharing.is_none());
    }
}
