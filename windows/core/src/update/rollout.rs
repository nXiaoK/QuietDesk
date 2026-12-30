//! Shared selection for the Windows, Android and Linux release clients.
//! The rollout envelope authenticates the digest of a second, platform-signed manifest.
use super::{UpdatePublicKey, UpdateVersion, sha256_hex, verified_payload};
use serde::{Deserialize, Serialize};

const PREFIX: &[u8] = b"QuietDesk-rollout-policy-v1\n";
const BUCKET_DOMAIN: &[u8] = b"QuietDesk-rollout-bucket-v1\n";
const MAX_LIFETIME: u64 = 31 * 86400;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Channel {
    #[default]
    Stable,
    Beta,
}

impl Channel {
    pub fn name(self) -> &'static str {
        match self {
            Self::Stable => "stable",
            Self::Beta => "beta",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Platform {
    Windows,
    Android,
    Linux,
}

impl Platform {
    fn name(self) -> &'static str {
        match self {
            Self::Windows => "windows",
            Self::Android => "android",
            Self::Linux => "linux",
        }
    }

    pub fn policy_url(self, channel: Channel) -> String {
        format!("https://desk.xiaok.eu.org/api/v1/updates/{}/{}.json", channel.name(), self.name())
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct Target {
    pub version: String,
    pub build: u64,
    #[serde(rename = "manifestSHA256")]
    pub manifest_sha256: String,
}

fn version(value: &str) -> Result<UpdateVersion, String> {
    let parsed = UpdateVersion::parse(value).map_err(|e| e.to_string())?;
    if value.split('.').any(|part| part.parse::<i32>().is_err()) {
        return Err("Invalid version component".into());
    }
    Ok(parsed)
}

impl Target {
    fn validate(&self) -> Result<UpdateVersion, String> {
        if !(1..=i32::MAX as u64).contains(&self.build)
            || self.manifest_sha256.len() != 64
            || !self.manifest_sha256.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
        {
            return Err("Invalid rollout target".into());
        }
        version(&self.version)
    }

    pub fn manifest_url(&self, platform: Platform) -> String {
        format!("https://github.com/nXiaoK/QuietDesk/releases/download/v{}/QuietDesk-{}-update.json", self.version, platform.name())
    }
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Policy {
    schema: u8,
    channel: Channel,
    platform: Platform,
    pub sequence: u64,
    pub issued_at: u64,
    pub expires_at: u64,
    pub paused: bool,
    blocked: Vec<String>,
    percent: u8,
    candidate: Target,
    fallback: Option<Target>,
    #[serde(skip)]
    pub payload_sha256: String,
}

impl Policy {
    pub fn verify(bytes: &[u8], keys: &[UpdatePublicKey], platform: Platform, channel: Channel) -> Result<Self, String> {
        let payload = verified_payload(bytes, keys, PREFIX).map_err(|e| e.to_string())?;
        let mut policy: Self = serde_json::from_slice(&payload).map_err(|_| "Invalid rollout policy")?;
        if policy.schema != 1
            || policy.platform != platform
            || policy.channel != channel
            || !(1..=9_007_199_254_740_991).contains(&policy.sequence)
            || policy.percent > 100
            || policy.expires_at <= policy.issued_at
            || policy.expires_at - policy.issued_at > MAX_LIFETIME
            || policy.blocked.len() > 64
            || policy.blocked.iter().any(|v| version(v).is_err())
        {
            return Err("Invalid rollout policy scope or limits".into());
        }
        let candidate = policy.candidate.validate()?;
        if let Some(other) = &policy.fallback
            && (other.validate()? >= candidate || other.build >= policy.candidate.build)
        {
            return Err("Invalid rollout fallback".into());
        }
        policy.payload_sha256 = sha256_hex(&payload);
        Ok(policy)
    }

    /// Call only for an authentic, currently active response. A signed conflict must
    /// stop this check, even when a usable cached envelope exists.
    pub fn accepts_revision(&self, sequence: u64, payload_sha256: &str) -> Result<bool, String> {
        if self.sequence == sequence && self.payload_sha256 != payload_sha256 {
            return Err("Conflicting rollout policy sequence".into());
        }
        Ok(self.sequence >= sequence)
    }

    pub fn select(&self, now: u64, seed: &[u8; 32], current_version: &str, current_build: u64) -> Result<Option<Target>, String> {
        if !(self.issued_at..self.expires_at).contains(&now) {
            return Err("Rollout policy outside its validity period".into());
        }
        if self.paused {
            return Ok(None);
        }
        let allowed = |t: &Target| !self.blocked.contains(&t.version);
        let chosen =
            if bucket(seed) < self.percent && allowed(&self.candidate) { Some(&self.candidate) } else { self.fallback.as_ref().filter(|t| allowed(t)) };
        if let Some(target) = chosen
            && target.build > current_build
            && version(&target.version)? > version(current_version)?
        {
            return Ok(Some(target.clone()));
        }
        Ok(None)
    }
}

pub fn bucket(seed: &[u8; 32]) -> u8 {
    let digest = openssl::sha::sha256(&[BUCKET_DOMAIN, seed].concat());
    (u32::from_be_bytes(digest[..4].try_into().unwrap()) % 100) as u8
}

// Keep the verified envelope and its high-water mark in one atomic write, even
// for a pause or an expired policy. A missing network response never clears it.
#[derive(Serialize, Deserialize)]
struct StoredPolicy {
    sequence: u64,
    payload_sha256: String,
    envelope: String,
}

fn local_file(path: &std::path::Path) -> std::io::Result<Option<Vec<u8>>> {
    use std::io::{ErrorKind, Read};
    let mut data = vec![];
    match std::fs::File::open(path) {
        Ok(file) => file.take((3 * super::MAX_ENVELOPE_BYTES) as u64).read_to_end(&mut data)?,
        Err(e) if e.kind() == ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(e),
    };
    Ok(Some(data))
}

fn save(path: &std::path::Path, bytes: &[u8]) -> std::io::Result<()> {
    use std::io::Write;
    let temp = path.with_extension(uuid::Uuid::new_v4().to_string());
    let mut options = std::fs::OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
    let mut file = options.open(&temp)?;
    let result = file.write_all(bytes).and_then(|_| file.sync_all());
    drop(file);
    result.and_then(|_| std::fs::rename(&temp, path)).inspect_err(|_| {
        let _ = std::fs::remove_file(&temp);
    })
}

pub fn resolve(
    dir: &std::path::Path,
    keys: &[UpdatePublicKey],
    platform: Platform,
    channel: Channel,
    now: u64,
    fresh: Option<&[u8]>,
) -> Result<(Policy, [u8; 32]), String> {
    let storage = |_| "Cannot open update policy storage".to_string();
    std::fs::create_dir_all(dir).map_err(storage)?;
    let lock = std::fs::OpenOptions::new().write(true).create(true).truncate(false).open(dir.join("updates.lock")).map_err(storage)?;
    lock.try_lock().map_err(|_| "Another update check is in progress")?;
    let seed_file = dir.join("seed");
    let seed = match local_file(&seed_file).map_err(storage)? {
        Some(seed) => seed.try_into().map_err(|_| "Invalid update seed")?,
        None => {
            let mut bytes = [0; 32];
            openssl::rand::rand_bytes(&mut bytes).map_err(|e| e.to_string())?;
            save(&seed_file, &bytes).map_err(storage)?;
            bytes
        }
    };
    let path = dir.join(format!("{}-{}.json", platform.name(), channel.name()));
    let cached: Option<StoredPolicy> =
        local_file(&path).map_err(storage)?.map(|data| serde_json::from_slice(&data)).transpose().map_err(|_| "Cannot read update policy high-water mark")?;
    let verify = |data: &[u8]| Policy::verify(data, keys, platform, channel).ok().filter(|p| (p.issued_at..p.expires_at).contains(&now));
    let same = |old: &StoredPolicy, p: &Policy| p.sequence == old.sequence && p.payload_sha256 == old.payload_sha256;
    if let Some(bytes) = fresh
        && let Some(policy) = verify(bytes)
        && policy.accepts_revision(cached.as_ref().map_or(0, |old| old.sequence), cached.as_ref().map_or("", |old| old.payload_sha256.as_str()))?
    {
        let next = StoredPolicy {
            sequence: policy.sequence,
            payload_sha256: policy.payload_sha256.clone(),
            envelope: String::from_utf8(bytes.to_vec()).map_err(|_| "Invalid policy encoding")?,
        };
        save(&path, &serde_json::to_vec(&next).map_err(|e| e.to_string())?).map_err(storage)?;
        return Ok((policy, seed));
    }
    let valid = cached.and_then(|old| verify(old.envelope.as_bytes()).filter(|policy| same(&old, policy)));
    valid.map(|p| (p, seed)).ok_or_else(|| "No verified, unexpired update policy".into())
}

impl Target {
    pub fn verify_windows(&self, bytes: &[u8], keys: &[UpdatePublicKey]) -> Result<super::WindowsUpdateManifest, String> {
        if sha256_hex(bytes) != self.manifest_sha256 {
            return Err("Windows manifest digest mismatch".into());
        }
        let super::VerificationResult::Supported(m) =
            super::verify_manifest(bytes, keys, super::PRODUCTION_APP_ID, false, "nXiaoK/QuietDesk").map_err(|e| e.to_string())?
        else {
            return Err("Unsupported Windows update format".into());
        };
        if m.version != self.version
            || m.build != self.build
            || m.release_notes_url != format!("https://github.com/nXiaoK/QuietDesk/releases/tag/v{}", self.version)
        {
            return Err("Windows manifest does not match rollout".into());
        }
        for (arch, pair) in &m.packages {
            let base = format!("https://github.com/nXiaoK/QuietDesk/releases/download/v{0}/QuietDesk-{0}-Windows-{arch}", self.version);
            if !matches!(arch.as_str(), "x64" | "arm64")
                || pair.portable.url != format!("{base}.zip")
                || pair.installer.as_ref().is_some_and(|i| i.url != format!("{base}-Setup.exe"))
            {
                return Err("Windows package path mismatch".into());
            }
        }
        Ok(m)
    }

    pub fn verify_linux(&self, bytes: &[u8], keys: &[UpdatePublicKey], arch: &str) -> Result<super::UpdateArchive, String> {
        #[derive(Deserialize)]
        #[serde(deny_unknown_fields)]
        struct Packages {
            amd64: super::UpdateArchive,
            arm64: super::UpdateArchive,
        }
        #[derive(Deserialize)]
        #[serde(deny_unknown_fields)]
        struct LinuxManifest {
            schema: u32,
            version: String,
            build: u64,
            packages: Packages,
        }
        if sha256_hex(bytes) != self.manifest_sha256 {
            return Err("Linux manifest digest mismatch".into());
        }
        let payload = verified_payload(bytes, keys, b"QuietDesk-linux-update-v1\n").map_err(|e| e.to_string())?;
        let m: LinuxManifest = serde_json::from_slice(&payload).map_err(|_| "Invalid Linux manifest")?;
        if m.schema != 1 || m.version != self.version || m.build != self.build {
            return Err("Linux manifest does not match rollout".into());
        }
        for (name, archive) in [("amd64", &m.packages.amd64), ("arm64", &m.packages.arm64)] {
            let expected = format!("https://github.com/nXiaoK/QuietDesk/releases/download/v{0}/quietdesk-client_{0}-{1}_{name}.deb", m.version, m.build);
            if archive.url != expected
                || archive.size == 0
                || archive.size > 512 * 1024 * 1024
                || archive.sha256.len() != 64
                || !archive.sha256.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
            {
                return Err("Invalid Linux package".into());
            }
        }
        match arch {
            "amd64" => Ok(m.packages.amd64),
            "arm64" => Ok(m.packages.arm64),
            _ => Err("Unsupported Linux architecture".into()),
        }
    }
}
