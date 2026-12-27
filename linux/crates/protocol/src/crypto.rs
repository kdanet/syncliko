use aws_lc_rs::{digest, hmac, rand::SecureRandom, signature};
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use std::fmt;

pub type Hash = [u8; 32];

pub fn b64(bytes: impl AsRef<[u8]>) -> String { URL_SAFE_NO_PAD.encode(bytes) }

pub fn unb64(text: &str) -> Option<Vec<u8>> { URL_SAFE_NO_PAD.decode(text).ok() }

pub fn unb64_32(text: &str) -> Option<Hash> { unb64(text)?.try_into().ok() }

pub fn sha256(parts: &[&[u8]]) -> Hash {
    let mut c = digest::Context::new(&digest::SHA256);
    for p in parts { c.update(p) }
    c.finish().as_ref().try_into().expect("32 bytes")
}

pub fn hmac256(key: &[u8], parts: &[&[u8]]) -> Hash {
    let mut c = hmac::Context::with_key(&hmac::Key::new(hmac::HMAC_SHA256, key));
    for p in parts { c.update(p) }
    c.sign().as_ref().try_into().expect("32 bytes")
}

/// Constant-time, for secrets.
pub fn same(a: &[u8], b: &[u8]) -> bool { aws_lc_rs::constant_time::verify_slices_are_equal(a, b).is_ok() }

pub fn random<const N: usize>() -> [u8; N] {
    let mut out = [0; N];
    aws_lc_rs::rand::SystemRandom::new().fill(&mut out).expect("the system has random numbers");
    out
}

/// A device: SHA-256 of the public key (SubjectPublicKeyInfo) it uses for TLS.
#[derive(Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct Key(pub Hash);

impl Key {
    pub fn of_spki(spki: &[u8]) -> Key { Key(sha256(&[spki])) }
    pub fn parse(text: &str) -> Option<Key> { unb64_32(text).map(Key) }
    /// The first eight characters, for lists in clip headers.
    pub fn short(&self) -> String { self.to_string()[..8].to_owned() }
}

impl fmt::Display for Key {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result { f.write_str(&b64(self.0)) }
}

impl fmt::Debug for Key {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result { f.write_str(&self.short()) }
}

/// What precedes the point in the SubjectPublicKeyInfo of a P-384 key.
const P384: [u8; 23] = [
    0x30, 0x76, 0x30, 0x10, 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01, 0x06, 0x05, 0x2b, 0x81, 0x04, 0x00, 0x22, 0x03, 0x62, 0x00,
];

pub fn spki_p384(point: &[u8]) -> Vec<u8> { [&P384[..], point].concat() }

/// Checks a DER signature. The kind of key is read from the SPKI; one this version doesn't know verifies nothing.
pub fn verify(spki: &[u8], message: &[u8], signature: &[u8]) -> bool {
    match spki.strip_prefix(&P384[..]) {
        Some(point) if point.len() == 97 => {
            signature::UnparsedPublicKey::new(&signature::ECDSA_P384_SHA384_ASN1, point).verify(message, signature).is_ok()
        }
        _ => false,
    }
}

/// Signs with the device's TLS key.
pub trait Signer {
    fn spki(&self) -> &[u8];
    fn sign(&self, message: &[u8]) -> Vec<u8>;
    fn key(&self) -> Key { Key::of_spki(self.spki()) }
}

/// A key held in memory.
pub struct SoftKey { pair: signature::EcdsaKeyPair, spki: Vec<u8> }

impl SoftKey {
    pub fn generate_pkcs8() -> Vec<u8> {
        signature::EcdsaKeyPair::generate_pkcs8(&signature::ECDSA_P384_SHA384_ASN1_SIGNING, &aws_lc_rs::rand::SystemRandom::new())
            .expect("a key can be made").as_ref().to_vec()
    }

    pub fn from_pkcs8(der: &[u8]) -> Option<SoftKey> {
        use signature::KeyPair;
        let pair = signature::EcdsaKeyPair::from_pkcs8(&signature::ECDSA_P384_SHA384_ASN1_SIGNING, der).ok()?;
        let spki = spki_p384(pair.public_key().as_ref());
        Some(SoftKey { pair, spki })
    }
}

impl Signer for SoftKey {
    fn spki(&self) -> &[u8] { &self.spki }
    fn sign(&self, message: &[u8]) -> Vec<u8> {
        self.pair.sign(&aws_lc_rs::rand::SystemRandom::new(), message).expect("signing works").as_ref().to_vec()
    }
}
