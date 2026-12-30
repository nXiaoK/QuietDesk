use super::{MAX_CERT_BYTES, relay_tls_builder};
use crate::error::{DeskError, Result};
use openssl::ssl::SslContext;
use openssl::x509::X509;
#[cfg(target_os = "android")]
use std::sync::RwLock;

#[cfg(target_os = "android")]
static ANDROID_CONTEXT: RwLock<Option<SslContext>> = RwLock::new(None);

fn trust_error() -> DeskError {
    DeskError::Pairing("无法加载 Android 系统根证书库".into())
}

/// Installs the DER trust anchors selected by the application's Android TrustManager.
#[cfg(target_os = "android")]
pub fn install_android_relay_system_anchors(roots: &[Vec<u8>]) -> Result<()> {
    let next = build_context(roots);
    let mut installed = ANDROID_CONTEXT.write().map_err(|_| trust_error())?;
    match next {
        Ok(context) => {
            *installed = Some(context);
            Ok(())
        }
        Err(error) => {
            *installed = None;
            Err(error)
        }
    }
}

#[cfg(target_os = "android")]
pub(super) fn context() -> Result<SslContext> {
    ANDROID_CONTEXT.read().map_err(|_| trust_error())?.clone().ok_or_else(trust_error)
}

fn build_context(roots: &[Vec<u8>]) -> Result<SslContext> {
    if roots.is_empty() || roots.len() > 1024 {
        return Err(trust_error());
    }
    let mut builder = relay_tls_builder()?;
    for der in roots {
        if der.is_empty() || der.len() > MAX_CERT_BYTES {
            return Err(trust_error());
        }
        let cert = X509::from_der(der).map_err(|_| trust_error())?;
        if cert.to_der().map_err(|_| trust_error())? != *der {
            return Err(trust_error());
        }
        builder.cert_store_mut().add_cert(cert).map_err(|_| trust_error())?;
    }
    Ok(builder.build())
}

#[cfg(test)]
mod tests {
    use super::*;
    use openssl::asn1::Asn1Time;
    use openssl::hash::MessageDigest;
    use openssl::pkey::{PKey, Private};
    use openssl::ssl::{Ssl, SslAcceptor, SslMethod};
    use openssl::x509::X509NameBuilder;
    use openssl::x509::extension::{BasicConstraints, ExtendedKeyUsage, SubjectAlternativeName};
    use std::pin::Pin;
    use tokio::net::{TcpListener, TcpStream};
    use tokio_openssl::SslStream;

    fn certificate(name: &str, issuer: Option<(&X509, &PKey<Private>)>) -> (X509, PKey<Private>) {
        let key = PKey::generate_ed25519().unwrap();
        let mut subject = X509NameBuilder::new().unwrap();
        subject.append_entry_by_text("CN", name).unwrap();
        let subject = subject.build();
        let mut builder = X509::builder().unwrap();
        builder.set_version(2).unwrap();
        builder.set_pubkey(&key).unwrap();
        builder.set_subject_name(&subject).unwrap();
        builder.set_issuer_name(issuer.map_or(subject.as_ref(), |(ca, _)| ca.subject_name())).unwrap();
        builder.set_not_before(&Asn1Time::days_from_now(0).unwrap()).unwrap();
        builder.set_not_after(&Asn1Time::days_from_now(1).unwrap()).unwrap();
        if let Some((issuer, _)) = issuer {
            let san = SubjectAlternativeName::new().dns(name).build(&builder.x509v3_context(Some(issuer), None)).unwrap();
            builder.append_extension(san).unwrap();
            builder.append_extension(ExtendedKeyUsage::new().server_auth().build().unwrap()).unwrap();
        } else {
            builder.append_extension(BasicConstraints::new().critical().ca().build().unwrap()).unwrap();
        }
        builder.sign(issuer.map_or(&key, |(_, key)| key), MessageDigest::null()).unwrap();
        (builder.build(), key)
    }

    async fn verify(context: &SslContext, leaf: &X509, key: &PKey<Private>, host: &str) -> bool {
        let mut acceptor = SslAcceptor::mozilla_intermediate_v5(SslMethod::tls_server()).unwrap();
        acceptor.set_certificate(leaf).unwrap();
        acceptor.set_private_key(key).unwrap();
        let acceptor = acceptor.build();
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            let (stream, _) = listener.accept().await.unwrap();
            let ssl = Ssl::new(acceptor.context()).unwrap();
            let mut stream = SslStream::new(ssl, stream).unwrap();
            Pin::new(&mut stream).accept().await
        });
        let mut ssl = Ssl::new(context).unwrap();
        super::super::set_relay_identity(ssl.param_mut(), &super::super::RelayEndpoint { host: host.into(), port: addr.port() }).unwrap();
        let mut stream = SslStream::new(ssl, TcpStream::connect(addr).await.unwrap()).unwrap();
        let accepted = Pin::new(&mut stream).connect().await.is_ok();
        assert_eq!(server.await.unwrap().is_ok(), accepted);
        accepted
    }

    #[tokio::test]
    async fn android_relay_anchors_validate_der_and_retain_tls_identity() {
        let (root, root_key) = certificate("Synthetic root", None);
        let (leaf, key) = certificate("trusted.invalid", Some((&root, &root_key)));
        let (other_root, other_key) = certificate("Other synthetic root", None);
        let (untrusted_leaf, untrusted_key) = certificate("trusted.invalid", Some((&other_root, &other_key)));
        let der = root.to_der().unwrap();
        let context = build_context(std::slice::from_ref(&der)).unwrap();
        assert!(verify(&context, &leaf, &key, "trusted.invalid").await);
        assert!(!verify(&context, &leaf, &key, "wrong.invalid").await);
        assert!(!verify(&context, &untrusted_leaf, &untrusted_key, "trusted.invalid").await);

        let mut trailing = der.clone();
        trailing.push(0);
        assert!(build_context(&[der, trailing]).is_err());
        assert!(build_context(&[]).is_err());
    }
}
