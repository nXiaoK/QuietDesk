//! Framing and transport for the account kernel's four-message QDAX1 exchange.

use crate::account::{
    AccountBridge, AccountBridgeError, AccountCredential, AccountDevice, DecisionAction, DeviceId, ExchangeDecision, ExchangeRejection, ExchangeResult,
    SessionId, TeamDeviceReference,
};
use serde::Deserialize;
use serde::de::DeserializeOwned;
use serde_json::{Value, json};
use std::future::Future;
use std::io;
use std::sync::Arc;
use std::time::Duration;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::time::timeout;
use uuid::Uuid;

pub const PREFIX: [u8; 5] = *b"QDPX\x01";
const MAX_FRAME: usize = 8192;
const FRAME_TIMEOUT: Duration = Duration::from_secs(10);
const VIEWER_RESULT_TIMEOUT: Duration = Duration::from_secs(75);
const CONFIRM_TIMEOUT: Duration = Duration::from_secs(60);

#[derive(Debug, thiserror::Error)]
pub enum ExchangeError {
    #[error("账号握手连接已断开：{0}")]
    Io(#[from] io::Error),
    #[error("等待账号握手超时")]
    Timeout,
    #[error("账号握手报文长度无效")]
    FrameLength,
    #[error(transparent)]
    Bridge(#[from] AccountBridgeError),
    #[error("账号内核返回的握手数据格式无效")]
    InvalidReply,
}

#[derive(Debug, thiserror::Error)]
pub enum ViewerExchangeError {
    #[error(transparent)]
    Start(ExchangeError),
    #[error("{source}")]
    BeforeHostReply { prefix_sent: bool, source: ExchangeError },
    #[error(transparent)]
    InvalidHostReply(ExchangeError),
    #[error(transparent)]
    AfterHostReply(ExchangeError),
}

impl ViewerExchangeError {
    pub fn retry_next_route(&self) -> bool {
        matches!(self, Self::BeforeHostReply { .. } | Self::InvalidHostReply(_))
    }

    pub fn closed_after_prefix(&self) -> bool {
        matches!(self, Self::BeforeHostReply {
            prefix_sent: true,
            source: ExchangeError::Io(error),
        } if matches!(error.kind(), io::ErrorKind::UnexpectedEof | io::ErrorKind::ConnectionReset | io::ErrorKind::BrokenPipe))
    }
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub enum HostExchangeResult {
    Approved,
    Denied,
    Rejected { reason: String },
}

#[derive(Deserialize)]
struct ViewerStart {
    session: String,
    send: String,
}

#[derive(Deserialize)]
struct HostStart {
    session: String,
}

#[derive(Deserialize)]
struct Step {
    done: bool,
    send: Option<String>,
    result: Option<Value>,
    decision: Option<ExchangeDecision>,
    rejected: Option<HostRejection>,
    #[serde(rename = "endSession")]
    end_session: Option<SessionId>,
}

#[derive(Deserialize)]
struct HostRejection {
    reason: String,
}

#[derive(Deserialize)]
struct ViewerResult {
    ok: bool,
    cred: Option<AccountCredential>,
    host: Option<AccountDevice>,
    #[serde(flatten)]
    rejection: Option<ExchangeRejection>,
}

fn request<T: DeserializeOwned>(bridge: &dyn AccountBridge, operation: &str, params: Value) -> Result<T, ExchangeError> {
    serde_json::from_value(bridge.request(operation, params)?).map_err(|_| ExchangeError::InvalidReply)
}

struct Session<'a> {
    bridge: &'a dyn AccountBridge,
    id: String,
    done: bool,
}

impl<'a> Session<'a> {
    fn new(bridge: &'a dyn AccountBridge, id: String) -> Self {
        Self { bridge, id, done: false }
    }

    fn step(&self, operation: &str, frame: &[u8]) -> Result<Step, ExchangeError> {
        request(self.bridge, operation, json!({"session": self.id, "recv": openssl::base64::encode_block(frame)}))
    }
}

impl Drop for Session<'_> {
    fn drop(&mut self) {
        if !self.done {
            let _ = self.bridge.request("qdax.cancel", json!({"session": self.id}));
        }
    }
}

/// Owns the already connected stream for one viewer exchange.
pub async fn request_account<S: AsyncRead + AsyncWrite + Unpin>(
    stream: S,
    bridge: &dyn AccountBridge,
    uuid: Uuid,
) -> Result<ExchangeResult, ViewerExchangeError> {
    request_viewer(stream, bridge, "qdax.viewer.start", json!({"mode": "account", "uuid": uuid})).await
}

/// As `request_account`, telling the host this viewer can supply an unattended password. An empty
/// `pin` asks whether the host wants one; the host answers with an `unattended_pin_*` rejection.
pub async fn request_account_unattended<S: AsyncRead + AsyncWrite + Unpin>(
    stream: S,
    bridge: &dyn AccountBridge,
    uuid: Uuid,
    pin: &str,
) -> Result<ExchangeResult, ViewerExchangeError> {
    request_viewer(stream, bridge, "qdax.viewer.start", json!({"mode": "account", "uuid": uuid, "unattendedPIN": pin})).await
}

/// Owns the already connected stream for one device ID exchange.
pub async fn request_code<S: AsyncRead + AsyncWrite + Unpin>(
    stream: S,
    bridge: &dyn AccountBridge,
    nid: DeviceId,
    secret: &str,
    session: &SessionId,
) -> Result<ExchangeResult, ViewerExchangeError> {
    request_viewer(stream, bridge, "qdax.viewer.start", json!({"mode": "code", "nid": nid, "secret": secret, "session": session})).await
}

struct StartedTeam {
    bridge: Arc<dyn AccountBridge>,
    start: Option<ViewerStart>,
}

impl Drop for StartedTeam {
    fn drop(&mut self) {
        if let Some(start) = self.start.take() {
            let _ = self.bridge.request("qdax.cancel", json!({"session": start.session}));
        }
    }
}

pub async fn request_team<S: AsyncRead + AsyncWrite + Unpin>(
    stream: S,
    bridge: Arc<dyn AccountBridge>,
    target: TeamDeviceReference,
    audience: Uuid,
) -> Result<ExchangeResult, ViewerExchangeError> {
    let mut pending = tokio::task::spawn_blocking(move || {
        let start = request(
            bridge.as_ref(),
            "qdax.viewer.organization",
            json!({
                "organizationId": target.organization_id,
                "machineId": target.machine_id,
                "directoryEpoch": target.directory_epoch,
                "expectedAudience": audience,
                "action": "desktop"
            }),
        )?;
        Ok::<_, ExchangeError>(StartedTeam { bridge, start: Some(start) })
    })
    .await
    .map_err(|_| ViewerExchangeError::Start(ExchangeError::InvalidReply))?
    .map_err(ViewerExchangeError::Start)?;
    let start = pending.start.take().expect("team grant has not started an exchange");
    request_started(stream, pending.bridge.as_ref(), start).await
}

async fn request_viewer<S: AsyncRead + AsyncWrite + Unpin>(
    stream: S,
    bridge: &dyn AccountBridge,
    operation: &str,
    params: Value,
) -> Result<ExchangeResult, ViewerExchangeError> {
    let start = request(bridge, operation, params).map_err(ViewerExchangeError::Start)?;
    request_started(stream, bridge, start).await
}

async fn request_started<S: AsyncRead + AsyncWrite + Unpin>(
    mut stream: S,
    bridge: &dyn AccountBridge,
    start: ViewerStart,
) -> Result<ExchangeResult, ViewerExchangeError> {
    use ViewerExchangeError::*;
    let mut session = Session::new(bridge, start.session);
    let frame = decode_frame(&start.send).map_err(Start)?;
    timeout(FRAME_TIMEOUT, stream.write_all(&PREFIX))
        .await
        .map_err(|_| ExchangeError::Timeout)
        .and_then(|result| result.map_err(ExchangeError::from))
        .map_err(|source| BeforeHostReply { prefix_sent: false, source })?;
    let before_h1 = |source| BeforeHostReply { prefix_sent: true, source };
    write_frame(&mut stream, &frame).await.map_err(before_h1)?;
    let h1 = read_frame(&mut stream, FRAME_TIMEOUT).await.map_err(before_h1)?;
    let v2 = session.step("qdax.viewer.step", &h1).map_err(|error| {
        if matches!(&error, ExchangeError::Bridge(error) if error.code == "handshake") { InvalidHostReply(error) } else { AfterHostReply(error) }
    })?;
    write_frame(&mut stream, &v2.outbound(false).map_err(AfterHostReply)?).await.map_err(AfterHostReply)?;

    let h2 = read_frame(&mut stream, VIEWER_RESULT_TIMEOUT).await.map_err(AfterHostReply)?;
    let step = session.step("qdax.viewer.step", &h2).map_err(AfterHostReply)?;
    let Step { done: true, send: None, result: Some(result), decision: None, rejected: None, end_session: None } = step else {
        return Err(AfterHostReply(ExchangeError::InvalidReply));
    };
    let result: ViewerResult = serde_json::from_value(result).map_err(|_| AfterHostReply(ExchangeError::InvalidReply))?;
    let result = match result {
        ViewerResult { ok: true, cred: Some(credential), host: Some(host), rejection }
            if rejection.as_ref().is_none_or(|empty| empty.reason.is_empty() && empty.message.is_empty() && empty.retry_after == 0) =>
        {
            ExchangeResult::Approved { credential, host }
        }
        ViewerResult { ok: false, cred: None, host: None, rejection: Some(rejection) } if !rejection.reason.is_empty() => ExchangeResult::Rejected(rejection),
        _ => return Err(AfterHostReply(ExchangeError::InvalidReply)),
    };
    session.done = true;
    Ok(result)
}

/// What an unattended host answers a same-account viewer.
pub enum UnattendedAnswer {
    Allow(AccountCredential),
    Deny,
    /// One of the `unattended_pin_*` reasons; only valid for a viewer that offered a password.
    Reject(&'static str),
}

/// As `serve`, for a host that admits viewers by its unattended password instead of a person.
pub async fn serve_unattended<S, F, D>(mut stream: S, bridge: &dyn AccountBridge, decide: F) -> Result<HostExchangeResult, ExchangeError>
where
    S: AsyncRead + AsyncWrite + Unpin,
    F: FnOnce(ExchangeDecision) -> D,
    D: Future<Output = UnattendedAnswer>,
{
    let start: HostStart = request(bridge, "qdax.host.start", json!({}))?;
    let mut session = Session::new(bridge, start.session);
    let v1 = read_frame(&mut stream, FRAME_TIMEOUT).await?;
    let h1 = session.step("qdax.host.step", &v1)?.outbound(false)?;
    write_frame(&mut stream, &h1).await?;

    let v2 = read_frame(&mut stream, FRAME_TIMEOUT).await?;
    let (frame, result, end_session) = match session.step("qdax.host.step", &v2)? {
        step if step.done => step.host_result(None)?,
        Step { done: false, send: None, result: None, decision: Some(decision), rejected: None, end_session: None } => {
            let (params, local) = match decide(decision).await {
                UnattendedAnswer::Allow(cred) => (json!({"session": session.id, "allow": true, "cred": cred}), HostExchangeResult::Approved),
                UnattendedAnswer::Deny => (json!({"session": session.id, "allow": false}), HostExchangeResult::Denied),
                UnattendedAnswer::Reject(reason) => (json!({"session": session.id, "allow": false, "rejection": reason}), HostExchangeResult::Denied),
            };
            let finish: Step = request(bridge, "qdax.host.finish", params)?;
            session.done = true;
            finish.host_result(Some(local))?
        }
        _ => return Err(ExchangeError::InvalidReply),
    };
    session.done = true;
    let written = write_frame(&mut stream, &frame).await;
    if let Some(id) = end_session {
        let _ = bridge.request("session.flushEnd", json!({"session": id}));
    }
    written?;
    Ok(result)
}

/// Owns the stream after the listener has consumed the account prefix. The callback must register an
/// allowed credential before returning it. A confirmation timeout finishes the exchange as denied.
pub async fn serve<S, F, D>(stream: S, bridge: &dyn AccountBridge, decide: F) -> Result<HostExchangeResult, ExchangeError>
where
    S: AsyncRead + AsyncWrite + Unpin,
    F: FnOnce(ExchangeDecision) -> D,
    D: Future<Output = Result<Option<AccountCredential>, ExchangeError>>,
{
    let (result, _) =
        serve_with_approval(stream, bridge, |decision| async { Ok(decide(decision).await?.map(|credential| (credential, ()))) }, |()| async { Ok(()) }).await?;
    Ok(result)
}

/// Commits staged app state only after the kernel authorizes H2, and retains it
/// through the write so the caller can discard or roll back unannounced grants.
pub async fn serve_with_approval<S, F, D, P, C, A>(
    mut stream: S,
    bridge: &dyn AccountBridge,
    decide: F,
    authorize: C,
) -> Result<(HostExchangeResult, Option<P>), ExchangeError>
where
    S: AsyncRead + AsyncWrite + Unpin,
    F: FnOnce(ExchangeDecision) -> D,
    D: Future<Output = Result<Option<(AccountCredential, P)>, ExchangeError>>,
    C: FnOnce(P) -> A,
    A: Future<Output = Result<P, ExchangeError>>,
{
    let start: HostStart = request(bridge, "qdax.host.start", json!({}))?;
    let mut session = Session::new(bridge, start.session);
    let v1 = read_frame(&mut stream, FRAME_TIMEOUT).await?;
    let h1 = session.step("qdax.host.step", &v1)?.outbound(false)?;
    write_frame(&mut stream, &h1).await?;

    let v2 = read_frame(&mut stream, FRAME_TIMEOUT).await?;
    let step = session.step("qdax.host.step", &v2)?;
    let mut committed = None;
    let (frame, result, end_session) = match step {
        step if step.done => step.host_result(None)?,
        Step { done: false, send: None, result: None, decision: Some(decision), rejected: None, end_session: None } => {
            let credential = match decision.action {
                DecisionAction::Approve => decide(decision).await?,
                DecisionAction::Confirm => timeout(CONFIRM_TIMEOUT, decide(decision)).await.unwrap_or(Ok(None))?,
            };
            let (params, local, pending) = match credential {
                Some((cred, pending)) => (json!({"session": session.id, "allow": true, "cred": cred}), HostExchangeResult::Approved, Some(pending)),
                None => (json!({"session": session.id, "allow": false}), HostExchangeResult::Denied, None),
            };
            let finish: Step = request(bridge, "qdax.host.finish", params)?;
            let result = finish.host_result(Some(local))?;
            session.done = true;
            if result.1 == HostExchangeResult::Approved {
                committed = Some(authorize(pending.ok_or(ExchangeError::InvalidReply)?).await?);
            }
            result
        }
        _ => return Err(ExchangeError::InvalidReply),
    };
    session.done = true;
    let written = write_frame(&mut stream, &frame).await;
    if let Some(id) = end_session {
        let _ = bridge.request("session.flushEnd", json!({"session": id}));
    }
    written?;
    Ok((result, committed))
}

impl Step {
    fn host_result(self, local: Option<HostExchangeResult>) -> Result<(Vec<u8>, HostExchangeResult, Option<SessionId>), ExchangeError> {
        let Self { done: true, send: Some(send), result: None, decision: None, rejected, end_session } = self else {
            return Err(ExchangeError::InvalidReply);
        };
        let result = match (rejected, local) {
            (Some(rejection), _) if !rejection.reason.is_empty() => HostExchangeResult::Rejected { reason: rejection.reason },
            (None, Some(HostExchangeResult::Denied)) => HostExchangeResult::Denied,
            (None, Some(HostExchangeResult::Approved)) if end_session.is_none() => HostExchangeResult::Approved,
            _ => return Err(ExchangeError::InvalidReply),
        };
        Ok((decode_frame(&send)?, result, end_session))
    }

    fn outbound(self, expected_done: bool) -> Result<Vec<u8>, ExchangeError> {
        match self {
            Self { done, send: Some(send), result: None, decision: None, rejected: None, end_session: None } if done == expected_done => decode_frame(&send),
            _ => Err(ExchangeError::InvalidReply),
        }
    }
}

fn decode_frame(frame: &str) -> Result<Vec<u8>, ExchangeError> {
    if frame.is_empty() || frame.len() > MAX_FRAME.div_ceil(3) * 4 {
        return Err(ExchangeError::FrameLength);
    }
    let bytes = crate::update::decode_base64_strict(frame).ok_or(ExchangeError::InvalidReply)?;
    check_len(bytes.len())?;
    Ok(bytes)
}

fn check_len(len: usize) -> Result<u16, ExchangeError> {
    if (1..=MAX_FRAME).contains(&len) { Ok(len as u16) } else { Err(ExchangeError::FrameLength) }
}

async fn read_frame<S: AsyncRead + Unpin>(stream: &mut S, deadline: Duration) -> Result<Vec<u8>, ExchangeError> {
    timeout(deadline, async {
        let len = check_len(usize::from(stream.read_u16().await?))?;
        let mut frame = vec![0; usize::from(len)];
        stream.read_exact(&mut frame).await?;
        Ok(frame)
    })
    .await
    .map_err(|_| ExchangeError::Timeout)?
}

async fn write_frame<S: AsyncWrite + Unpin>(stream: &mut S, frame: &[u8]) -> Result<(), ExchangeError> {
    timeout(FRAME_TIMEOUT, async {
        stream.write_u16(frame.len() as u16).await?;
        stream.write_all(frame).await?;
        stream.flush().await?;
        Ok(())
    })
    .await
    .map_err(|_| ExchangeError::Timeout)?
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::account::DecisionAction;

    #[test]
    fn only_a_connection_closed_after_the_prefix_suggests_a_legacy_host() {
        let eof = || ExchangeError::Io(io::ErrorKind::UnexpectedEof.into());
        let legacy = ViewerExchangeError::BeforeHostReply { prefix_sent: true, source: eof() };
        assert!(legacy.closed_after_prefix());
        let no_prefix = ViewerExchangeError::BeforeHostReply { prefix_sent: false, source: eof() };
        assert!(!no_prefix.closed_after_prefix());
        let deadline = ViewerExchangeError::BeforeHostReply { prefix_sent: true, source: ExchangeError::Timeout };
        assert!(!deadline.closed_after_prefix());
    }

    #[tokio::test]
    async fn canceling_team_grant_start_closes_transport_and_cancels_late_exchange() {
        use std::sync::{Mutex, mpsc};
        use tokio::sync::oneshot;

        struct DelayedTeam {
            starting: Mutex<Option<oneshot::Sender<Value>>>,
            release: Mutex<mpsc::Receiver<()>>,
            canceled: Mutex<Option<oneshot::Sender<Value>>>,
        }
        impl AccountBridge for DelayedTeam {
            fn request(&self, op: &str, params: Value) -> Result<Value, AccountBridgeError> {
                match op {
                    "qdax.viewer.organization" => {
                        self.starting.lock().unwrap().take().unwrap().send(params).unwrap();
                        self.release.lock().unwrap().recv_timeout(Duration::from_secs(2)).unwrap();
                        Ok(json!({"session":"pending-team","send":"dGVzdA=="}))
                    }
                    "qdax.cancel" => {
                        self.canceled.lock().unwrap().take().unwrap().send(params).unwrap();
                        Ok(json!({}))
                    }
                    _ => panic!("unexpected team operation {op}"),
                }
            }
        }

        let (starting, started) = oneshot::channel();
        let (canceled, ended) = oneshot::channel();
        let (resume, release) = mpsc::channel();
        let bridge = Arc::new(DelayedTeam { starting: Mutex::new(Some(starting)), release: Mutex::new(release), canceled: Mutex::new(Some(canceled)) });
        let reference = TeamDeviceReference { organization_id: Uuid::new_v4(), machine_id: Uuid::new_v4(), directory_epoch: 0 };
        let audience = Uuid::new_v4();
        let (viewer, mut host) = tokio::io::duplex(64);
        let task = tokio::spawn(request_team(viewer, bridge, reference, audience));
        assert_eq!(
            timeout(Duration::from_secs(2), started).await.unwrap().unwrap(),
            json!({
                "organizationId":reference.organization_id, "machineId":reference.machine_id, "directoryEpoch":0,
                "expectedAudience":audience, "action":"desktop"
            })
        );
        task.abort();
        assert!(task.await.unwrap_err().is_cancelled());
        assert_eq!(host.read(&mut [0]).await.unwrap(), 0);
        resume.send(()).unwrap();
        assert_eq!(timeout(Duration::from_secs(2), ended).await.unwrap().unwrap(), json!({"session":"pending-team"}));
    }

    #[tokio::test]
    async fn host_credentials_are_committed_before_h2_only_after_authoritative_approval() {
        use crate::pairing::PairingKey;
        use crate::tls::CredentialScope;
        use std::sync::atomic::{AtomicBool, Ordering};
        use uuid::Uuid;

        struct Host {
            rejected: bool,
            finished: AtomicBool,
        }
        impl AccountBridge for Host {
            fn request(&self, operation: &str, params: Value) -> Result<Value, AccountBridgeError> {
                Ok(match (operation, params["recv"].as_str()) {
                    ("qdax.host.start", _) => json!({"session": "test"}),
                    ("qdax.host.step", Some("djE=")) => json!({"done": false, "send": "aDE="}),
                    ("qdax.host.step", Some("djI=")) => json!({
                        "done": false, "decision": {
                            "mode": "code", "action": "confirm", "scope": "desktop", "exp": 1,
                            "peer": {"uuid": Uuid::new_v4(), "nid": 123456789, "name": "fixture",
                                     "platform": "android", "account":"fixture", "sameAccount": false},
                        }
                    }),
                    ("qdax.host.finish", _) => {
                        assert_eq!(params["allow"], true);
                        self.finished.store(true, Ordering::Release);
                        let mut reply = json!({"done": true, "send": "aDI="});
                        if self.rejected {
                            reply["rejected"] = json!({"reason": "not_allowed"});
                        }
                        reply
                    }
                    _ => panic!("unexpected test exchange operation"),
                })
            }
        }

        for rejected in [false, true] {
            let bridge = Host { rejected, finished: AtomicBool::new(false) };
            let committed = AtomicBool::new(false);
            let (host, mut viewer) = tokio::io::duplex(48);
            let exchange = serve_with_approval(
                host,
                &bridge,
                |decision| async move {
                    let credential = AccountCredential {
                        id: Uuid::new_v4(),
                        key: PairingKey::generate().unwrap(),
                        scope: CredentialScope::Desktop,
                        exp: 0,
                        persistent: true,
                    };
                    assert_eq!(decision.action, DecisionAction::Confirm);
                    Ok(Some((credential, 1)))
                },
                |pending| {
                    assert!(bridge.finished.load(Ordering::Acquire));
                    committed.store(true, Ordering::Release);
                    std::future::ready(Ok(pending))
                },
            );

            let transfer = async {
                write_frame(&mut viewer, b"v1").await.unwrap();
                assert_eq!(read_frame(&mut viewer, FRAME_TIMEOUT).await.unwrap(), b"h1");
                write_frame(&mut viewer, b"v2").await.unwrap();
                assert_eq!(read_frame(&mut viewer, FRAME_TIMEOUT).await.unwrap(), b"h2");
                assert_eq!(committed.load(Ordering::Acquire), !rejected);
            };
            let (result, ()) = tokio::join!(exchange, transfer);
            let (result, token) = result.unwrap();
            assert_eq!(token, (!rejected).then_some(1));
            assert_eq!(matches!(result, HostExchangeResult::Approved), !rejected);
        }
    }

    #[tokio::test]
    async fn inbound_frames_enforce_the_wire_length_before_reading_payload() {
        for length in [0_u16, 8193] {
            let (mut source, mut receive) = tokio::io::duplex(8);
            source.write_u16(length).await.unwrap();
            assert!(matches!(read_frame(&mut receive, FRAME_TIMEOUT).await, Err(ExchangeError::FrameLength)));
        }

        let (mut source, mut receive) = tokio::io::duplex(MAX_FRAME + 2);
        let payload = vec![0x42; MAX_FRAME];
        write_frame(&mut source, &payload).await.unwrap();
        assert_eq!(read_frame(&mut receive, FRAME_TIMEOUT).await.unwrap(), payload);
    }
}
