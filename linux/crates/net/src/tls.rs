//! TLS 1.3 with a key of our own on both sides. The key is all that counts: no authorities, names or dates (§1).

use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::crypto::{CryptoProvider, aws_lc_rs as provider, verify_tls13_signature};
use rustls::pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer, ServerName, UnixTime};
use rustls::server::danger::{ClientCertVerified, ClientCertVerifier};
use rustls::{ClientConfig, DigitallySignedStruct, DistinguishedName, Error, ServerConfig, SignatureScheme};
use std::io;
use std::sync::Arc;
use std::time::Duration;
use syncliko_protocol::crypto::{Key, SoftKey};
use tokio::net::TcpStream;
use tokio_rustls::{TlsAcceptor, TlsConnector, TlsStream};

pub struct Identity { pub signer: SoftKey, pub pkcs8: Vec<u8>, pub certificate: Vec<u8> }

impl Identity {
    pub fn generate() -> Identity {
        let pkcs8 = SoftKey::generate_pkcs8();
        let certificate = certificate(&pkcs8).expect("a fresh key makes a certificate");
        Identity::load(pkcs8, certificate).expect("a fresh key loads")
    }
    pub fn load(pkcs8: Vec<u8>, certificate: Vec<u8>) -> Option<Identity> { Some(Identity { signer: SoftKey::from_pkcs8(&pkcs8)?, pkcs8, certificate }) }
}

/// Self-signed, with a neutral name: anybody who connects can read it.
fn certificate(pkcs8: &[u8]) -> Result<Vec<u8>, rcgen::Error> {
    let key = rcgen::KeyPair::from_pkcs8_der_and_sign_algo(&PrivatePkcs8KeyDer::from(pkcs8), &rcgen::PKCS_ECDSA_P384_SHA384)?;
    let mut p = rcgen::CertificateParams::new(vec![])?;
    p.distinguished_name = rcgen::DistinguishedName::new();
    p.distinguished_name.push(rcgen::DnType::CommonName, "Syncliko");
    p.key_usages = vec![rcgen::KeyUsagePurpose::DigitalSignature];
    p.extended_key_usages = vec![rcgen::ExtendedKeyUsagePurpose::ServerAuth, rcgen::ExtendedKeyUsagePurpose::ClientAuth];
    (p.not_before, p.not_after) = (rcgen::date_time_ymd(2026, 1, 1), rcgen::date_time_ymd(2076, 1, 1));
    Ok(p.self_signed(&key)?.der().to_vec())
}

pub fn spki_of(certificate: &CertificateDer<'_>) -> Result<Vec<u8>, Error> {
    let cert = webpki::EndEntityCert::try_from(certificate).map_err(|_| Error::General("unreadable certificate".into()))?;
    Ok(cert.subject_public_key_info().as_ref().to_vec())
}

fn crypto() -> Arc<CryptoProvider> {
    let mut p = provider::default_provider();
    // X25519 and P-256 come last: they are under the same suspicion as P-256 keys, but not every system can be told to do without.
    p.kx_groups = vec![provider::kx_group::X25519MLKEM768, provider::kx_group::SECP384R1, provider::kx_group::X25519, provider::kx_group::SECP256R1];
    Arc::new(p)
}

/// Checks that the peer holds the key it shows, and on the dialling side that it's the one we expect. Whether a caller is trusted is
/// decided afterwards, from the statements.
#[derive(Debug)]
struct ByKey { expected: Option<Key>, crypto: Arc<CryptoProvider> }

impl ByKey {
    fn check(&self, cert: &CertificateDer<'_>) -> Result<(), Error> {
        let key = Key::of_spki(&spki_of(cert)?);
        if self.expected.is_none_or(|e| e == key) { Ok(()) } else { Err(Error::General("another device answered".into())) }
    }
}

impl ServerCertVerifier for ByKey {
    fn verify_server_cert(&self, cert: &CertificateDer<'_>, _: &[CertificateDer<'_>], _: &ServerName<'_>, _: &[u8], _: UnixTime) -> Result<ServerCertVerified, Error> {
        self.check(cert).map(|_| ServerCertVerified::assertion())
    }
    fn verify_tls12_signature(&self, _: &[u8], _: &CertificateDer<'_>, _: &DigitallySignedStruct) -> Result<HandshakeSignatureValid, Error> { Err(Error::General("TLS 1.3 only".into())) }
    fn verify_tls13_signature(&self, m: &[u8], c: &CertificateDer<'_>, d: &DigitallySignedStruct) -> Result<HandshakeSignatureValid, Error> {
        verify_tls13_signature(m, c, d, &self.crypto.signature_verification_algorithms)
    }
    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> { self.crypto.signature_verification_algorithms.supported_schemes() }
}

impl ClientCertVerifier for ByKey {
    /// Empty: some systems send no certificate if the list doesn't name its issuer.
    fn root_hint_subjects(&self) -> &[DistinguishedName] { &[] }
    fn verify_client_cert(&self, cert: &CertificateDer<'_>, _: &[CertificateDer<'_>], _: UnixTime) -> Result<ClientCertVerified, Error> {
        self.check(cert).map(|_| ClientCertVerified::assertion())
    }
    fn verify_tls12_signature(&self, _: &[u8], _: &CertificateDer<'_>, _: &DigitallySignedStruct) -> Result<HandshakeSignatureValid, Error> { Err(Error::General("TLS 1.3 only".into())) }
    fn verify_tls13_signature(&self, m: &[u8], c: &CertificateDer<'_>, d: &DigitallySignedStruct) -> Result<HandshakeSignatureValid, Error> {
        verify_tls13_signature(m, c, d, &self.crypto.signature_verification_algorithms)
    }
    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> { self.crypto.signature_verification_algorithms.supported_schemes() }
}

pub struct Tls { crypto: Arc<CryptoProvider>, certificate: Vec<u8>, pkcs8: Vec<u8>, acceptor: TlsAcceptor }

/// An open connection and who is at the other end.
pub struct Secured { pub stream: TlsStream<TcpStream>, pub peer: Key, pub spki: Vec<u8> }

impl Tls {
    pub fn new(identity: &Identity) -> Result<Tls, Error> {
        let crypto = crypto();
        let mut c = ServerConfig::builder_with_provider(crypto.clone()).with_protocol_versions(&[&rustls::version::TLS13])?
            .with_client_cert_verifier(Arc::new(ByKey { expected: None, crypto: crypto.clone() }))
            .with_single_cert(vec![identity.certificate.clone().into()], private(&identity.pkcs8))?;
        c.alpn_protocols = vec![syncliko_protocol::ALPN.to_vec()];
        // A resumed session skips the certificate.
        c.send_tls13_tickets = 0;
        c.session_storage = Arc::new(rustls::server::NoServerSessionStorage {});
        Ok(Tls { crypto, certificate: identity.certificate.clone(), pkcs8: identity.pkcs8.clone(), acceptor: TlsAcceptor::from(Arc::new(c)) })
    }

    pub async fn accept(&self, tcp: TcpStream) -> io::Result<Secured> {
        prepare(&tcp);
        let stream = timeout(10, self.acceptor.accept(tcp)).await?;
        secured(stream.into())
    }

    pub async fn connect(&self, address: (&str, u16), peer: Option<Key>) -> io::Result<Secured> {
        let tcp = timeout(5, TcpStream::connect(address)).await?;
        prepare(&tcp);
        let verifier = Arc::new(ByKey { expected: peer, crypto: self.crypto.clone() });
        let mut c = ClientConfig::builder_with_provider(self.crypto.clone()).with_protocol_versions(&[&rustls::version::TLS13]).map_err(io::Error::other)?
            .dangerous().with_custom_certificate_verifier(verifier)
            .with_client_auth_cert(vec![self.certificate.clone().into()], private(&self.pkcs8)).map_err(io::Error::other)?;
        c.alpn_protocols = vec![syncliko_protocol::ALPN.to_vec()];
        c.resumption = rustls::client::Resumption::disabled();
        c.enable_sni = false;
        let name = ServerName::try_from("syncliko").expect("a valid name");
        let stream = timeout(8, TlsConnector::from(Arc::new(c)).connect(name, tcp)).await?;
        secured(stream.into())
    }
}

fn private(pkcs8: &[u8]) -> PrivateKeyDer<'static> { PrivateKeyDer::Pkcs8(pkcs8.to_vec().into()) }

fn prepare(tcp: &TcpStream) { let _ = tcp.set_nodelay(true); }

async fn timeout<T>(seconds: u64, f: impl Future<Output = io::Result<T>>) -> io::Result<T> {
    tokio::time::timeout(Duration::from_secs(seconds), f).await.unwrap_or_else(|_| Err(io::ErrorKind::TimedOut.into()))
}

fn secured(stream: TlsStream<TcpStream>) -> io::Result<Secured> {
    let (_, tls) = stream.get_ref();
    // Without ALPN at the other end rustls accepts the connection all the same.
    if tls.alpn_protocol() != Some(syncliko_protocol::ALPN) { return Err(io::Error::other("not Syncliko")) }
    let cert = tls.peer_certificates().and_then(|c| c.first()).ok_or_else(|| io::Error::other("no certificate"))?;
    let spki = spki_of(cert).map_err(io::Error::other)?;
    Ok(Secured { peer: Key::of_spki(&spki), spki, stream })
}
