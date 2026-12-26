//! Pairing (§5): both sides commit to random numbers before revealing them, so nobody can search for a key that yields a wanted code.

use crate::crypto::{Hash, Key, hmac256, random, same, sha256};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum How { Invite = 0, Compare = 1 }

pub fn commit(joiner: Key, inviter: Key, nonce: &Hash) -> Hash { sha256(&[b"commit", &joiner.0, &inviter.0, nonce]) }

/// Everything both sides have seen. `start` and `answer` are the headers as sent.
pub fn transcript(how: How, joiner: Key, inviter: Key, start: &[u8], answer: &[u8], joiner_nonce: &Hash, inviter_nonce: &Hash) -> Hash {
    sha256(&[b"syncliko-pair-2", &[how as u8], &joiner.0, &inviter.0, &sha256(&[start]), &sha256(&[answer]), joiner_nonce, inviter_nonce])
}

/// The six digits both screens show, as "123 456".
pub fn digits(transcript: &Hash) -> String {
    let n = u64::from_be_bytes(sha256(&[b"sas", transcript])[..8].try_into().unwrap()) % 1_000_000;
    format!("{:03} {:03}", n / 1000, n % 1000)
}

pub fn joiner_proof(token: &[u8], transcript: &Hash) -> Hash { hmac256(token, &[b"J", transcript]) }
pub fn inviter_proof(token: &[u8], transcript: &Hash) -> Hash { hmac256(token, &[b"I", transcript]) }
pub fn proof_matches(a: &[u8], b: &Hash) -> bool { same(a, b) }

/// `syncliko://pair/<base32>`: what a QR code or a pasted link carries.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Invite { pub key: Key, pub token: [u8; 16], pub port: u16, pub hosts: Vec<String> }

const SCHEME: &str = "syncliko://pair/";
const ALPHABET: &[u8; 32] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZ234567";

impl Invite {
    pub fn new(key: Key, port: u16, hosts: Vec<String>) -> Invite { Invite { key, token: random(), port, hosts } }

    pub fn bytes(&self) -> Vec<u8> {
        let mut out = vec![crate::VERSION as u8];
        out.extend(self.key.0);
        out.extend(self.token);
        out.extend(self.port.to_be_bytes());
        for h in self.hosts.iter().filter(|h| h.is_ascii() && !h.is_empty() && h.len() < 256) {
            out.push(h.len() as u8);
            out.extend(h.as_bytes());
        }
        out
    }

    pub fn url(&self) -> String { format!("{SCHEME}{}", base32(&self.bytes())) }

    pub fn parse(text: &str) -> Option<Invite> {
        let b = unbase32(text.trim().strip_prefix(SCHEME)?)?;
        if *b.first()? != crate::VERSION as u8 || b.len() < 51 { return None }
        let port = u16::from_be_bytes(b[49..51].try_into().ok()?);
        let (mut hosts, mut rest) = (vec![], &b[51..]);
        while let Some((&n, more)) = rest.split_first() {
            let host = std::str::from_utf8(more.get(..n as usize)?).ok()?;
            if n == 0 || !host.is_ascii() || host.chars().any(|c| c.is_control() || c.is_whitespace()) { return None }
            hosts.push(host.to_owned());
            rest = &more[n as usize..];
        }
        (port != 0).then(|| Invite { key: Key(b[1..33].try_into().unwrap()), token: b[33..49].try_into().unwrap(), port, hosts })
    }
}

fn base32(bytes: &[u8]) -> String {
    let (mut out, mut buffer, mut bits) = (String::new(), 0u32, 0);
    for &b in bytes {
        buffer = buffer << 8 | b as u32;
        bits += 8;
        while bits >= 5 { bits -= 5; out.push(ALPHABET[(buffer >> bits & 31) as usize] as char); }
        buffer &= (1 << bits) - 1;
    }
    if bits > 0 { out.push(ALPHABET[(buffer << (5 - bits) & 31) as usize] as char) }
    out
}

fn unbase32(text: &str) -> Option<Vec<u8>> {
    let (mut out, mut buffer, mut bits) = (vec![], 0u32, 0);
    for c in text.bytes() {
        buffer = buffer << 5 | ALPHABET.iter().position(|a| *a == c.to_ascii_uppercase())? as u32;
        bits += 5;
        if bits >= 8 { bits -= 8; out.push((buffer >> bits) as u8); buffer &= (1 << bits) - 1; }
    }
    (buffer == 0 && bits < 5).then_some(out)
}
