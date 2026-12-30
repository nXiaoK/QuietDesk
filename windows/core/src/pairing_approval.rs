//! First-contact approval and per-device grants. This stream only exchanges
//! pairing records. A separate, authenticated TLS connection carries the desktop.

use crate::error::{DeskError, Result};
use crate::pairing::PairingKey;
use crate::relay::hkdf_sha256_32;
use openssl::derive::Deriver;
use openssl::memcmp;
use openssl::pkey::{Id, PKey, Private};
use openssl::rand::rand_bytes;
use openssl::sha::Sha256;
use openssl::symm::{Cipher, decrypt_aead, encrypt_aead};
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;
use uuid::Uuid;

const APPROVAL_PREFIX: [u8; 5] = *b"QDPA\x01";
const TRUSTED_PREFIX: [u8; 5] = *b"QDPT\x01";
const COMMIT_CONTEXT: &[u8] = b"QuietDesk Approval Commit v1";
const TRANSCRIPT_CONTEXT: &[u8] = b"QuietDesk Approval Transcript v1";
const SAS_INFO: &[u8] = b"QuietDesk Approval SAS v1";
const GRANT_INFO: &[u8] = b"QuietDesk Approval Grant v1";
const MAX_FRAME: usize = 160;
const OPENING_HEADER: usize = 64;
const MAX_NAME: usize = 96;
const EXCHANGE_TIMEOUT: Duration = Duration::from_secs(10);
pub const APPROVAL_TIMEOUT: Duration = Duration::from_secs(60);
const GRANT_NONCE_LEN: usize = 12;
const GRANT_TAG_LEN: usize = 16;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Grant {
    pub id: Uuid,
    pub key: PairingKey,
}

impl Grant {
    pub fn generate() -> Result<Self> {
        Ok(Self { id: Uuid::new_v4(), key: PairingKey::generate()? })
    }
}

#[derive(Debug, PartialEq, Eq)]
pub enum Incoming {
    Legacy,
    Approval,
    Trusted(Uuid),
    Exchange,
}

/// Distinguishes a new transport prefix from a legacy TLS ClientHello. Leaves
/// the first TLS byte unread so existing peers use the unchanged handshake.
pub async fn classify(stream: &mut TcpStream) -> Result<Incoming> {
    tokio::time::timeout(EXCHANGE_TIMEOUT, async {
        let mut first = [0];
        if stream.peek(&mut first).await? == 0 {
            return Err(std::io::Error::from(std::io::ErrorKind::UnexpectedEof).into());
        }
        if first[0] != b'Q' {
            return Ok(Incoming::Legacy);
        }
        let mut prefix = [0; 5];
        stream.read_exact(&mut prefix).await?;
        match prefix {
            APPROVAL_PREFIX => Ok(Incoming::Approval),
            crate::account_exchange::PREFIX => Ok(Incoming::Exchange),
            TRUSTED_PREFIX => {
                let mut id = [0; 16];
                stream.read_exact(&mut id).await?;
                let id = Uuid::from_bytes(id);
                if id.is_nil() {
                    return Err(invalid());
                }
                Ok(Incoming::Trusted(id))
            }
            _ => Err(invalid()),
        }
    })
    .await
    .map_err(|_| timeout())?
}

pub(crate) async fn write_trusted_prefix(stream: &mut TcpStream, id: Uuid) -> Result<()> {
    if id.is_nil() {
        return Err(invalid());
    }
    let mut header = [0; 21];
    header[..5].copy_from_slice(&TRUSTED_PREFIX);
    header[5..].copy_from_slice(id.as_bytes());
    tokio::time::timeout(EXCHANGE_TIMEOUT, stream.write_all(&header)).await.map_err(|_| timeout())??;
    Ok(())
}

struct Opening {
    key: PKey<Private>,
    bytes: Vec<u8>,
}

impl Opening {
    fn generate(name: &str) -> Result<Self> {
        let name = crate::messages::device_display_name(name);
        let name = &name[..name.floor_char_boundary(MAX_NAME)];
        validate_name(name)?;
        let key = PKey::generate_x25519().map_err(crypto)?;
        let mut bytes = key.raw_public_key().map_err(crypto)?;
        let mut nonce = [0; 32];
        rand_bytes(&mut nonce).map_err(crypto)?;
        bytes.extend_from_slice(&nonce);
        bytes.extend_from_slice(name.as_bytes());
        Ok(Self { key, bytes })
    }
}

fn validate_name(name: &str) -> Result<()> {
    if name.is_empty() || name.len() > MAX_NAME || name.chars().any(char::is_control) {
        return Err(invalid());
    }
    Ok(())
}

fn opening_name(bytes: &[u8]) -> Result<&str> {
    let name = std::str::from_utf8(bytes.get(OPENING_HEADER..).ok_or_else(invalid)?).map_err(|_| invalid())?;
    validate_name(name)?;
    Ok(name)
}

fn commit(role: u8, opening: &[u8]) -> [u8; 32] {
    let mut hash = Sha256::new();
    hash.update(COMMIT_CONTEXT);
    hash.update(&[role]);
    hash.update(opening);
    hash.finish()
}

fn verify_commit(role: u8, opening: &[u8], commitment: &[u8]) -> Result<()> {
    opening_name(opening)?;
    if commitment.len() != 32 || !memcmp::eq(&commit(role, opening), commitment) {
        return Err(DeskError::Pairing("连接请求校验失败".into()));
    }
    Ok(())
}

fn transcript(client: &[u8], host: &[u8]) -> [u8; 32] {
    let mut hash = Sha256::new();
    hash.update(TRANSCRIPT_CONTEXT);
    for opening in [client, host] {
        hash.update(&(opening.len() as u16).to_be_bytes());
        hash.update(opening);
    }
    hash.finish()
}

struct Secret {
    aead: [u8; 32],
    transcript: [u8; 32],
    code: String,
}

impl Secret {
    fn derive(ours: &Opening, theirs: &[u8], transcript: [u8; 32]) -> Result<Self> {
        let peer_key = PKey::public_key_from_raw_bytes(&theirs[..32], Id::X25519).map_err(|_| invalid())?;
        let mut agreement = Deriver::new(&ours.key).map_err(crypto)?;
        agreement.set_peer(&peer_key).map_err(|_| invalid())?;
        let material = agreement.derive_to_vec().map_err(|_| invalid())?;
        let sas = hkdf_sha256_32(&material, &transcript, SAS_INFO);
        let aead = hkdf_sha256_32(&material, &transcript, GRANT_INFO);
        let code = format!("{:08}", u32::from_be_bytes(sas[..4].try_into().expect("four bytes")) % 100_000_000);
        Ok(Self { aead, transcript, code })
    }

    fn seal_grant(&self, grant: Option<&Grant>) -> Result<Vec<u8>> {
        let mut nonce = [0; GRANT_NONCE_LEN];
        rand_bytes(&mut nonce).map_err(crypto)?;
        let mut tag = [0; GRANT_TAG_LEN];
        let mut plain = Vec::with_capacity(49);
        if let Some(grant) = grant {
            plain.push(1);
            plain.extend_from_slice(grant.id.as_bytes());
            plain.extend_from_slice(grant.key.bytes());
        } else {
            plain.push(0);
        }
        let encrypted = encrypt_aead(Cipher::aes_256_gcm(), &self.aead, Some(&nonce), &self.transcript, &plain, &mut tag).map_err(crypto)?;
        let mut frame = nonce.to_vec();
        frame.extend_from_slice(&encrypted);
        frame.extend_from_slice(&tag);
        Ok(frame)
    }

    fn open_grant(&self, frame: &[u8]) -> Result<Grant> {
        if !matches!(frame.len().checked_sub(GRANT_NONCE_LEN + GRANT_TAG_LEN), Some(1 | 49)) {
            return Err(invalid());
        }
        let (nonce, encrypted) = frame.split_at(GRANT_NONCE_LEN);
        let (ciphertext, tag) = encrypted.split_at(encrypted.len() - GRANT_TAG_LEN);
        let plain = decrypt_aead(Cipher::aes_256_gcm(), &self.aead, Some(nonce), &self.transcript, ciphertext, tag)
            .map_err(|_| DeskError::Pairing("连接授权校验失败".into()))?;
        match plain.as_slice() {
            [0] => Err(DeskError::Pairing("被控端拒绝了连接请求".into()).with_access_problem("denied")),
            [1, remainder @ ..] if remainder.len() == 48 => {
                let id = Uuid::from_slice(&remainder[..16]).map_err(|_| invalid())?;
                if id.is_nil() {
                    return Err(invalid());
                }
                let key = PairingKey::from_bytes(remainder[16..].try_into().expect("32-byte key"));
                Ok(Grant { id, key })
            }
            _ => Err(invalid()),
        }
    }
}

pub struct HostPending {
    stream: TcpStream,
    secret: Secret,
    display_name: String,
}

impl HostPending {
    pub fn display_name(&self) -> &str {
        &self.display_name
    }

    pub fn comparison_code(&self) -> &str {
        &self.secret.code
    }

    /// The viewer must remain present while the operator considers the request.
    /// An early disconnect or unexpected further input cancels the request.
    pub async fn disconnected(&mut self) {
        let _ = self.stream.read(&mut [0; 1]).await;
    }

    /// The host must persist a revocable grant before calling this method.
    pub async fn finish(mut self, grant: Option<&Grant>) -> Result<()> {
        let frame = self.secret.seal_grant(grant)?;
        tokio::time::timeout(EXCHANGE_TIMEOUT, write_frame(&mut self.stream, &frame)).await.map_err(|_| timeout())?
    }
}

/// Handles an inbound approval stream after the caller consumes its prefix.
pub async fn accept(mut stream: TcpStream, name: &str) -> Result<HostPending> {
    stream.set_nodelay(true)?;
    let host = Opening::generate(name)?;
    tokio::time::timeout(EXCHANGE_TIMEOUT, async {
        let client_commit = read_commit(&mut stream).await?;
        write_frame(&mut stream, &commit(1, &host.bytes)).await?;
        let client = read_frame(&mut stream).await?;
        verify_commit(0, &client, &client_commit)?;
        let display_name = crate::messages::device_display_name(opening_name(&client)?);
        let secret = Secret::derive(&host, &client, transcript(&client, &host.bytes))?;
        write_frame(&mut stream, &host.bytes).await?;
        Ok(HostPending { stream, secret, display_name })
    })
    .await
    .map_err(|_| timeout())?
}

pub async fn request(host: &str, port: u16, name: &str, on_code: impl FnOnce(String)) -> Result<Grant> {
    let stream = tokio::time::timeout(EXCHANGE_TIMEOUT, TcpStream::connect((host, port))).await.map_err(|_| timeout())??;
    request_on(stream, name, on_code).await
}

pub async fn request_on(mut stream: TcpStream, name: &str, on_code: impl FnOnce(String)) -> Result<Grant> {
    stream.set_nodelay(true)?;
    let client = Opening::generate(name)?;
    let secret = tokio::time::timeout(EXCHANGE_TIMEOUT, async {
        stream.write_all(&APPROVAL_PREFIX).await?;
        write_frame(&mut stream, &commit(0, &client.bytes)).await?;
        let host_commit = read_commit(&mut stream).await?;
        write_frame(&mut stream, &client.bytes).await?;
        let host = read_frame(&mut stream).await?;
        verify_commit(1, &host, &host_commit)?;
        Secret::derive(&client, &host, transcript(&client.bytes, &host))
    })
    .await
    .map_err(|_| timeout())??;
    on_code(secret.code.clone());
    let grant = tokio::time::timeout(APPROVAL_TIMEOUT + EXCHANGE_TIMEOUT, read_frame(&mut stream))
        .await
        .map_err(|_| DeskError::Pairing("等待被控端确认超时".into()))??;
    secret.open_grant(&grant)
}

async fn read_commit(stream: &mut TcpStream) -> Result<[u8; 32]> {
    read_frame(stream).await?.try_into().map_err(|_| invalid())
}

async fn read_frame(stream: &mut TcpStream) -> Result<Vec<u8>> {
    let len = stream.read_u16().await? as usize;
    if !(1..=MAX_FRAME).contains(&len) {
        return Err(invalid());
    }
    let mut bytes = vec![0; len];
    stream.read_exact(&mut bytes).await?;
    Ok(bytes)
}

async fn write_frame(stream: &mut TcpStream, payload: &[u8]) -> Result<()> {
    if !(1..=MAX_FRAME).contains(&payload.len()) {
        return Err(invalid());
    }
    let mut frame = Vec::with_capacity(2 + payload.len());
    frame.extend_from_slice(&(payload.len() as u16).to_be_bytes());
    frame.extend_from_slice(payload);
    stream.write_all(&frame).await?;
    Ok(())
}

fn invalid() -> DeskError {
    DeskError::invalid("连接授权握手格式无效")
}

fn timeout() -> DeskError {
    DeskError::Network("连接授权握手超时".into())
}

fn crypto(error: openssl::error::ErrorStack) -> DeskError {
    DeskError::platform(format!("连接授权加密失败：{error}"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn classifies_the_four_entry_points_without_consuming_their_payloads() {
        use tokio::net::TcpListener;

        let id = Uuid::new_v4();
        let mut trusted = TRUSTED_PREFIX.to_vec();
        trusted.extend_from_slice(id.as_bytes());
        for (header, route) in [
            (vec![], Incoming::Legacy),
            (APPROVAL_PREFIX.to_vec(), Incoming::Approval),
            (trusted, Incoming::Trusted(id)),
            (crate::account_exchange::PREFIX.to_vec(), Incoming::Exchange),
        ] {
            let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let mut client = TcpStream::connect(listener.local_addr().unwrap()).await.unwrap();
            client.write_all(&header).await.unwrap();
            client.write_u8(0x16).await.unwrap();
            let (mut server, _) = listener.accept().await.unwrap();
            assert_eq!(classify(&mut server).await.unwrap(), route);
            assert_eq!(server.read_u8().await.unwrap(), 0x16);
        }
    }

    #[test]
    fn commitment_rejects_changed_opening_and_wrong_role() {
        let opening = Opening::generate("test device").unwrap().bytes;
        let valid = commit(0, &opening);
        assert_eq!(openssl::sha::sha256(&[COMMIT_CONTEXT, &[0], &opening].concat()), valid);
        verify_commit(0, &opening, &valid).unwrap();
        assert!(verify_commit(1, &opening, &valid).is_err());
        let mut changed = opening;
        changed[45] ^= 1;
        assert!(verify_commit(0, &changed, &valid).is_err());
    }

    #[test]
    fn two_peers_compute_the_same_grant_key_and_code() {
        let client = Opening::generate("测试手机").unwrap();
        let host = Opening::generate("测试电脑").unwrap();
        let transcript = transcript(&client.bytes, &host.bytes);
        let from_client = Secret::derive(&client, &host.bytes, transcript).unwrap();
        let from_host = Secret::derive(&host, &client.bytes, transcript).unwrap();
        assert_eq!(from_client.code, from_host.code);
        assert_eq!(from_client.code.len(), 8);
        let grant = Grant::generate().unwrap();
        let mut wire = from_host.seal_grant(Some(&grant)).unwrap();
        assert_eq!(from_client.open_grant(&wire).unwrap(), grant);
        wire[12] ^= 1;
        assert!(from_client.open_grant(&wire).is_err());
        let denial = from_client.open_grant(&from_host.seal_grant(None).unwrap()).unwrap_err();
        assert_eq!(denial.access_problem().map(|problem| problem.code()), Some("denied"));
        assert!(!denial.is_retryable());
    }

    #[tokio::test]
    async fn raw_approval_handshake_waits_for_host_and_returns_the_grant() {
        use tokio::net::TcpListener;
        use tokio::sync::oneshot;

        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let grant = Grant::generate().unwrap();
        let (on_code, code) = oneshot::channel();
        let send = async {
            request("127.0.0.1", port, "手机", |value| {
                on_code.send(value).unwrap();
            })
            .await
            .unwrap()
        };
        let receive = async {
            let (mut stream, _) = listener.accept().await.unwrap();
            assert_eq!(classify(&mut stream).await.unwrap(), Incoming::Approval);
            let pending = accept(stream, "电脑").await.unwrap();
            assert_eq!(pending.display_name(), "手机");
            assert_eq!(pending.comparison_code(), code.await.unwrap());
            pending.finish(Some(&grant)).await.unwrap();
        };
        let (received, ()) = tokio::join!(send, receive);
        assert_eq!(received, grant);
    }
}
