//! Linux checks only on explicit request. The user stays in control of APT.
use crate::{Result, account, version};
use quietdesk_core::update::{
    MAX_ENVELOPE_BYTES, UpdatePublicKey,
    rollout::{Channel, Platform, resolve},
};
use serde::Deserialize;
use std::io::Read;
use std::os::unix::fs::DirBuilderExt;
use std::process::{Command, Stdio};
use std::time::{SystemTime, UNIX_EPOCH};

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Keys {
    public_keys: Vec<UpdatePublicKey>,
}

fn now() -> Result<u64> {
    Ok(SystemTime::now().duration_since(UNIX_EPOCH)?.as_secs())
}

fn response(bytes: Vec<u8>) -> Result<Vec<u8>> {
    let body = bytes
        .strip_suffix(b"200")
        .ok_or("更新服务器未返回 HTTP 200")?;
    if body.is_empty() || body.len() > MAX_ENVELOPE_BYTES {
        return Err("更新响应长度无效".into());
    }
    Ok(body.to_vec())
}

fn fetch(url: &str, manifest: bool) -> Result<Vec<u8>> {
    let mut request = Command::new("/usr/bin/curl");
    request
        .args([
            "-q",
            "--silent",
            "--fail",
            "--proto",
            "=https",
            "--proto-redir",
            "=https",
            "--connect-timeout",
            "10",
            "--max-time",
            "30",
            "--write-out",
            "%{http_code}",
            "--max-filesize",
        ])
        .arg(MAX_ENVELOPE_BYTES.to_string());
    if manifest {
        request.args(["--location", "--max-redirs", "5"]);
    }
    let mut child = request
        .arg(url)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .spawn()?;
    let mut bytes = vec![];
    // Some curl versions enforce --max-filesize only when Content-Length is present.
    let read = child
        .stdout
        .take()
        .unwrap()
        .take(MAX_ENVELOPE_BYTES as u64 + 4)
        .read_to_end(&mut bytes);
    if !child.wait()?.success() {
        return Err("无法获取更新信息".into());
    }
    read?;
    response(bytes)
}

pub(super) fn check(args: &[&str]) -> Result<()> {
    let channel = match args {
        [] | ["stable"] => Channel::Stable,
        ["beta"] => Channel::Beta,
        _ => return Err(crate::INVALID.into()),
    };
    let current = version();
    println!(
        "QuietDesk {} ({}) · {}",
        current.version,
        current.build,
        channel.name()
    );
    if channel == Channel::Beta {
        println!("此次查询测试版。测试版可能不稳定，切回稳定渠道不会自动降级。");
    }

    // Keep account state private even if this is the first command run after installation.
    let dir = account::state_directory()?.join("updates");
    std::fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(&dir)?;
    let keys: Keys = serde_json::from_str(include_str!("../../../Resources/update-feed.json"))?;
    let fresh = fetch(&Platform::Linux.policy_url(channel), false).ok();
    let (policy, seed) = resolve(
        &dir,
        &keys.public_keys,
        Platform::Linux,
        channel,
        now()?,
        fresh.as_deref(),
    )?;
    let Some(target) = policy.select(now()?, &seed, &current.version, current.build)? else {
        println!(
            "{}",
            if policy.paused {
                "更新已暂停。"
            } else {
                "当前渠道没有可用的更高版本。"
            }
        );
        return Ok(());
    };
    let bytes = fetch(&target.manifest_url(Platform::Linux), true)?;
    let arch = match std::env::consts::ARCH {
        "x86_64" => "amd64",
        "aarch64" => "arm64",
        _ => return Err("不支持当前架构".into()),
    };
    let package = target.verify_linux(&bytes, &keys.public_keys, arch)?;
    if now()? >= policy.expires_at {
        return Err("更新策略已过期，请重新检查。".into());
    }
    println!(
        "QuietDesk {} ({}) · {} 字节\n{}\nSHA-256  {}\n请手动下载 DEB，核对摘要后使用 APT 安装。",
        target.version, target.build, package.size, package.url, package.sha256
    );
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_bounded_success_bodies_and_local_channel_names() {
        assert_eq!(response(b"body200".to_vec()).unwrap(), b"body");
        for bad in [
            b"body301".to_vec(),
            b"body404".to_vec(),
            b"200".to_vec(),
            [vec![0; MAX_ENVELOPE_BYTES + 1], b"200".to_vec()].concat(),
        ] {
            assert!(response(bad).is_err());
        }
        assert!(check(&["https://other.invalid"]).is_err());
        assert!(check(&["stable", "beta"]).is_err());
    }
}
