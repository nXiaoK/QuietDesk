//! An authenticated, versioned local document. Each filename is part of
//! the authentication context. Only callers with a compile-time store name
//! may use it, never a path supplied by a remote endpoint or the WebView.
use super::*;
use openssl::{
    rand::rand_bytes,
    symm::{Cipher, decrypt_aead, encrypt_aead},
};
use serde::{Serialize, de::DeserializeOwned};
use std::{
    fs::File,
    io::{self, Read, Write},
    path::Path,
};

const MAX: usize = 8 * 1024 * 1024;
const MAGIC: &[u8; 4] = b"QDV1";

fn read(path: &Path, limit: usize) -> crate::Result<Vec<u8>> {
    let stat = fs::symlink_metadata(path)?;
    if !stat.is_file() || stat.permissions().mode() & 0o077 != 0 || stat.len() > limit as u64 {
        return Err("Expected a private workspace file".into());
    }
    let mut data = Vec::new();
    File::open(path)?
        .take(limit as u64 + 1)
        .read_to_end(&mut data)?;
    if data.len() > limit {
        return Err("Workspace file too large".into());
    }
    Ok(data)
}
fn publish(directory: &Path, path: &Path, data: &[u8], replace: bool) -> crate::Result<()> {
    let tmp = directory.join(format!(".{}.tmp", token()));
    let mut file = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&tmp)?;
    let result = (|| -> io::Result<()> {
        file.write_all(data)?;
        file.sync_all()?;
        drop(file);
        if replace {
            fs::rename(&tmp, path)?
        } else {
            fs::hard_link(&tmp, path)?;
            fs::remove_file(&tmp)?;
        }
        File::open(directory)?.sync_all()
    })();
    if result.is_err() {
        let _ = fs::remove_file(tmp);
    }
    Ok(result?)
}

fn key(dir: &Path, init: bool) -> crate::Result<[u8; 32]> {
    let path = dir.join("workspace.key");
    if init && !path.try_exists()? {
        for entry in fs::read_dir(dir)? {
            if entry?.path().extension().is_some_and(|ext| ext == "qdv") {
                return Err("Missing key for saved workspace documents".into());
            }
        }
        let mut key = [0; 32];
        rand_bytes(&mut key)?;
        publish(dir, &path, &key, false)?;
    }
    read(&path, 32)?
        .try_into()
        .map_err(|_| "Invalid workspace key".into())
}

pub(super) fn load<T: DeserializeOwned + Default>(
    dir: &Path,
    name: &'static str,
) -> crate::Result<T> {
    let path = dir.join(name);
    match fs::symlink_metadata(&path) {
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(T::default()),
        Err(e) => return Err(e.into()),
        Ok(_) => {}
    }
    let data = read(&path, MAX + 32)?;
    if data.len() < 32 || &data[..4] != MAGIC {
        return Err("Invalid workspace document".into());
    }
    let plain = decrypt_aead(
        Cipher::aes_256_gcm(),
        &key(dir, false)?,
        Some(&data[4..16]),
        name.as_bytes(),
        &data[32..],
        &data[16..32],
    )?;
    Ok(serde_json::from_slice(&plain)?)
}

pub(super) fn save<T: Serialize>(dir: &Path, name: &'static str, value: &T) -> crate::Result<()> {
    let data = serde_json::to_vec(value)?;
    if data.len() > MAX {
        return Err("Workspace document too large".into());
    }
    let path = dir.join(name);
    let key = key(dir, !path.try_exists()?)?;
    let mut nonce = [0u8; 12];
    rand_bytes(&mut nonce)?;
    let mut tag = [0u8; 16];
    let bytes = encrypt_aead(
        Cipher::aes_256_gcm(),
        &key,
        Some(&nonce),
        name.as_bytes(),
        &data,
        &mut tag,
    )?;
    let sealed = [MAGIC.as_slice(), &nonce, &tag, &bytes].concat();
    publish(dir, &path, &sealed, true)
}

#[test]
fn private_workspace_files_are_scoped_and_never_replaced_on_read_failure() {
    use std::os::unix::fs::symlink;
    let dir = std::env::temp_dir().join(token());
    DirBuilder::new().mode(0o700).create(&dir).unwrap();
    let value = json!({"name":"a unique private test fixture"});
    save(&dir, "sample", &value).unwrap();
    let path = dir.join("sample");
    let bytes = fs::read(&path).unwrap();
    assert!(!String::from_utf8_lossy(&bytes).contains("private test fixture"));
    assert_eq!(load::<Value>(&dir, "sample").unwrap(), value);
    fs::write(dir.join("other"), &bytes).unwrap();
    assert!(load::<Value>(&dir, "other").is_err());
    save(&dir, "sample", &value).unwrap();
    assert_ne!(bytes, fs::read(&path).unwrap());
    let mut bad = bytes;
    bad[16] ^= 1;
    fs::write(&path, &bad).unwrap();
    assert!(load::<Value>(&dir, "sample").is_err());
    assert_eq!(fs::read(&path).unwrap(), bad);
    symlink(&path, dir.join("linked")).unwrap();
    assert!(load::<Value>(&dir, "linked").is_err());
    save(&dir, "private.qdv", &value).unwrap();
    fs::remove_file(dir.join("workspace.key")).unwrap();
    assert!(load::<Value>(&dir, "private.qdv").is_err());
    assert!(save(&dir, "second.qdv", &value).is_err());
    assert!(!dir.join("workspace.key").exists());
    fs::remove_dir_all(dir).unwrap();
}
