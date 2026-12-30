use super::RelayEndpoint;
use crate::error::{DeskError, Result};
use foreign_types::ForeignTypeRef;
use openssl::ssl::SslRef;
use openssl::x509::{X509, X509Ref};
use std::net::IpAddr;
use std::ptr::{NonNull, null, null_mut};
use tokio::time::{Instant, timeout_at};
use windows_sys::Win32::Security::Cryptography::{
    AUTHTYPE_SERVER, CERT_CHAIN_CONTEXT, CERT_CHAIN_DISABLE_AIA, CERT_CHAIN_PARA, CERT_CHAIN_POLICY_PARA, CERT_CHAIN_POLICY_SSL, CERT_CHAIN_POLICY_STATUS,
    CERT_CONTEXT, CERT_STORE_ADD_ALWAYS, CERT_STORE_PROV_MEMORY, CERT_USAGE_MATCH, CTL_USAGE, CertAddEncodedCertificateToStore, CertCloseStore,
    CertCreateCertificateContext, CertFreeCertificateChain, CertFreeCertificateContext, CertGetCertificateChain, CertOpenStore,
    CertVerifyCertificateChainPolicy, HCERTSTORE, HTTPSPolicyCallbackData, HTTPSPolicyCallbackData_0, USAGE_MATCH_TYPE_AND, X509_ASN_ENCODING,
    szOID_PKIX_KP_SERVER_AUTH,
};

struct AdditionalStore(HCERTSTORE);

impl Drop for AdditionalStore {
    fn drop(&mut self) {
        unsafe { CertCloseStore(self.0, 0) };
    }
}

struct Certificate(NonNull<CERT_CONTEXT>);

impl Drop for Certificate {
    fn drop(&mut self) {
        unsafe { CertFreeCertificateContext(self.0.as_ptr()) };
    }
}

struct Chain(NonNull<CERT_CHAIN_CONTEXT>);

impl Drop for Chain {
    fn drop(&mut self) {
        unsafe { CertFreeCertificateChain(self.0.as_ptr()) };
    }
}

fn trust_error() -> DeskError {
    DeskError::Pairing("Windows 无法验证中继节点的证书链或地址".into())
}

pub(super) async fn verify(ssl: &SslRef, leaf: X509, endpoint: &RelayEndpoint, deadline: Instant) -> Result<()> {
    // The peer chain on a TLS client starts with the leaf.
    let intermediates = ssl.peer_cert_chain().into_iter().flatten().skip(1).map(X509Ref::to_owned).collect::<Vec<_>>();
    let host = endpoint.host.clone();
    let task = tokio::task::spawn_blocking(move || verify_chain(&leaf, &intermediates, &host));
    timeout_at(deadline, task).await.map_err(|_| DeskError::Network("中继 TLS 证书校验超时".into()))?.map_err(|_| trust_error())?
}

fn verify_chain(leaf: &X509Ref, intermediates: &[X509], host: &str) -> Result<()> {
    let mut server_name = Vec::new();
    if let Ok(ip) = host.parse::<IpAddr>() {
        let bytes = match ip {
            IpAddr::V4(ip) => ip.octets().to_vec(),
            IpAddr::V6(ip) => ip.octets().to_vec(),
        };
        if unsafe { openssl_sys::X509_check_ip(leaf.as_ptr(), bytes.as_ptr(), bytes.len(), 0) } != 1 {
            return Err(trust_error());
        }
    } else {
        server_name.extend(host.encode_utf16());
        server_name.push(0);
    }

    let der = leaf.to_der().map_err(|_| trust_error())?;
    let cert = unsafe { CertCreateCertificateContext(X509_ASN_ENCODING, der.as_ptr(), der.len() as u32) };
    let cert = Certificate(NonNull::new(cert).ok_or_else(trust_error)?);

    let store = unsafe { CertOpenStore(CERT_STORE_PROV_MEMORY, 0, 0, 0, null()) };
    if store.is_null() {
        return Err(trust_error());
    }
    let store = AdditionalStore(store);
    for intermediate in intermediates {
        let der = intermediate.to_der().map_err(|_| trust_error())?;
        let added = unsafe { CertAddEncodedCertificateToStore(store.0, X509_ASN_ENCODING, der.as_ptr(), der.len() as u32, CERT_STORE_ADD_ALWAYS, null_mut()) };
        if added == 0 {
            return Err(trust_error());
        }
    }

    let mut server_auth = szOID_PKIX_KP_SERVER_AUTH.cast_mut();
    let params = CERT_CHAIN_PARA {
        cbSize: size_of::<CERT_CHAIN_PARA>() as u32,
        RequestedUsage: CERT_USAGE_MATCH { dwType: USAGE_MATCH_TYPE_AND, Usage: CTL_USAGE { cUsageIdentifier: 1, rgpszUsageIdentifier: &mut server_auth } },
        ..Default::default()
    };
    let mut chain = null_mut();
    let built = unsafe { CertGetCertificateChain(null_mut(), cert.0.as_ptr(), null(), store.0, &params, CERT_CHAIN_DISABLE_AIA, null(), &mut chain) };
    if built == 0 {
        return Err(trust_error());
    }
    let chain = Chain(NonNull::new(chain).ok_or_else(trust_error)?);
    let mut ssl_policy = HTTPSPolicyCallbackData {
        Anonymous: HTTPSPolicyCallbackData_0 { cbSize: size_of::<HTTPSPolicyCallbackData>() as u32 },
        dwAuthType: AUTHTYPE_SERVER,
        fdwChecks: 0,
        pwszServerName: if server_name.is_empty() { null_mut() } else { server_name.as_mut_ptr() },
    };
    let policy = CERT_CHAIN_POLICY_PARA {
        cbSize: size_of::<CERT_CHAIN_POLICY_PARA>() as u32,
        dwFlags: 0,
        pvExtraPolicyPara: std::ptr::from_mut(&mut ssl_policy).cast(),
    };
    let mut status = CERT_CHAIN_POLICY_STATUS { cbSize: size_of::<CERT_CHAIN_POLICY_STATUS>() as u32, ..Default::default() };
    let verified = unsafe { CertVerifyCertificateChainPolicy(CERT_CHAIN_POLICY_SSL, chain.0.as_ptr(), &policy, &mut status) };
    if verified == 0 || status.dwError != 0 {
        return Err(trust_error());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::super::{RelayCredential, RelayMessage, RelayOp, RelayTrust, read_relay_message, write_relay_message};
    use super::*;
    use openssl::ssl::{Ssl, SslAcceptor, SslFiletype, SslMethod};
    use std::path::{Path, PathBuf};
    use std::pin::Pin;
    use std::sync::Arc;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::time::Duration;
    use tokio::net::TcpListener;
    use tokio::time::timeout;
    use tokio_openssl::SslStream;

    async fn round_trip(fixture: &Path, chain: &str, host: &str, trusted: bool) {
        const WAIT: Duration = Duration::from_secs(10);
        let mut acceptor = SslAcceptor::mozilla_intermediate_v5(SslMethod::tls_server()).unwrap();
        acceptor.set_certificate_chain_file(fixture.join(chain)).unwrap();
        acceptor.set_private_key_file(fixture.join("leaf.key"), SslFiletype::PEM).unwrap();
        let acceptor = acceptor.build();
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let endpoint = RelayEndpoint { host: host.into(), port: listener.local_addr().unwrap().port() };
        let server = tokio::spawn(async move {
            let (stream, _) = listener.accept().await.unwrap();
            let ssl = Ssl::new(acceptor.context()).unwrap();
            let mut stream = SslStream::new(ssl, stream).unwrap();
            Pin::new(&mut stream).accept().await.unwrap();
            if let Ok(request) = read_relay_message(&mut stream, WAIT).await {
                assert_eq!(request.ticket.as_deref(), Some("synthetic-ticket"));
                write_relay_message(&mut stream, &RelayMessage::new(RelayOp::Info)).await.unwrap();
                return true;
            }
            false
        });

        let calls = Arc::new(AtomicUsize::new(0));
        let provider_calls = calls.clone();
        let credential = RelayCredential::ticket(move || {
            provider_calls.fetch_add(1, Ordering::SeqCst);
            async { Ok("synthetic-ticket".into()) }
        });
        let result = credential.open(&endpoint, &RelayTrust::System, RelayMessage::new(RelayOp::Info), WAIT).await;
        if trusted {
            assert!(result.is_ok(), "{chain} on {host}: {:?}", result.err());
        } else {
            let Err(error) = result else {
                panic!("untrusted relay must reject before requesting a ticket");
            };
            assert_eq!(error.to_string(), trust_error().to_string(), "{chain} on {host}");
        }
        assert_eq!(calls.load(Ordering::SeqCst), usize::from(trusted));
        assert_eq!(timeout(WAIT, server).await.unwrap().unwrap(), trusted);
    }

    #[tokio::test]
    #[ignore = "requires a synthetic CA already installed in an isolated Windows test profile"]
    async fn windows_system_relay_authenticates_before_requesting_tickets() {
        let fixture = PathBuf::from(std::env::var_os("QUIETDESK_RELAY_WINDOWS_TRUST_FIXTURE").expect("the synthetic TLS fixture directory"));
        round_trip(&fixture, "valid.pem", "localhost", true).await;
        round_trip(&fixture, "valid.pem", "127.0.0.1", true).await;
        round_trip(&fixture, "wrong-name.pem", "localhost", false).await;
        round_trip(&fixture, "wrong-name.pem", "127.0.0.1", false).await;
        round_trip(&fixture, "untrusted.pem", "localhost", false).await;
    }
}
