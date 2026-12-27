//! Signed statements: "I started this network", "I added this device", "these are out" (§2).

use crate::crypto::{Hash, Key, Signer, b64, random, sha256, unb64, unb64_32, verify};
use std::collections::BTreeSet;

const CONTEXT: &[u8] = b"syncliko-net-2\0";
pub const MAX_BYTES: usize = 65_536;

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum Role { Limited, Full }

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Body {
    Start { spki: Vec<u8>, name: String, os: String },
    Add { spki: Vec<u8>, role: Role, after: BTreeSet<Hash>, name: String, os: String },
    Remove { targets: BTreeSet<Key>, keep: BTreeSet<Hash> },
    /// From a newer version. Kept and passed on, but it counts for nothing.
    Unknown,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Statement {
    pub id: Hash,
    pub net: Hash,
    pub by: Key,
    /// The signer's own start or add, by which it may sign. Its own id for a start.
    pub via: Hash,
    pub body: Body,
    /// Exactly what was signed.
    pub bytes: Vec<u8>,
    pub signature: Vec<u8>,
}

/// Names travel in statements without anything that JSON would escape or a terminal would act on.
pub fn clean_name(name: &str) -> String {
    let mut out = String::new();
    for c in name.trim().chars().filter(|c| !c.is_control()) {
        let c = match c { '"' => '\'', '\\' => '/', c => c };
        if out.len() + c.len_utf8() > 64 { break }
        out.push(c);
    }
    if out.is_empty() { "?".into() } else { out }
}

fn list<T: AsRef<[u8]>>(items: impl IntoIterator<Item = T>) -> String {
    items.into_iter().map(b64).collect::<Vec<_>>().join(",")
}

fn unlist(text: &str) -> Option<Vec<Hash>> {
    if text.is_empty() { return Some(vec![]) }
    text.split(',').map(unb64_32).collect()
}

impl AsRef<[u8]> for Key { fn as_ref(&self) -> &[u8] { &self.0 } }

impl Statement {
    pub fn start(signer: &impl Signer, name: &str, os: &str) -> Statement {
        Self::sign(signer, vec!["start".into(), b64(signer.spki()), clean_name(name), clean_name(os), b64(random::<16>())])
    }

    #[allow(clippy::too_many_arguments)]
    pub fn add(signer: &impl Signer, net: Hash, via: Hash, spki: &[u8], role: Role, after: &BTreeSet<Hash>, name: &str, os: &str) -> Statement {
        let role = if role == Role::Full { "full" } else { "limited" };
        Self::sign(signer, vec![
            "add".into(), b64(net), signer.key().to_string(), b64(via), b64(spki), role.into(), list(after), clean_name(name), clean_name(os), b64(random::<16>()),
        ])
    }

    pub fn remove(signer: &impl Signer, net: Hash, via: Hash, targets: &BTreeSet<Key>, keep: &BTreeSet<Hash>) -> Statement {
        Self::sign(signer, vec!["remove".into(), b64(net), signer.key().to_string(), b64(via), list(targets), list(keep), b64(random::<16>())])
    }

    fn sign(signer: &impl Signer, parts: Vec<String>) -> Statement {
        let bytes = serde_json::to_vec(&parts).expect("strings serialize");
        let signature = signer.sign(&[CONTEXT, &bytes].concat());
        Self::parse(bytes, signature).expect("what we sign can be read")
    }

    /// Reads the bytes. Says nothing about the signature: see [`Statement::is_signed_by`].
    pub fn parse(bytes: Vec<u8>, signature: Vec<u8>) -> Option<Statement> {
        // Without escapes there is only one way to read an array of strings, in any language.
        if bytes.len() > MAX_BYTES || bytes.contains(&b'\\') { return None }
        let p: Vec<String> = serde_json::from_slice(&bytes).ok()?;
        let id = sha256(&[&bytes]);
        if p.first()? == "start" {
            if p.len() < 5 { return None }
            let spki = unb64(&p[1])?;
            let by = Key::of_spki(&spki);
            return Some(Statement { id, net: id, by, via: id, body: Body::Start { spki, name: p[2].clone(), os: p[3].clone() }, bytes, signature });
        }
        if p.len() < 4 { return None }
        let (net, by, via) = (unb64_32(&p[1])?, Key::parse(&p[2])?, unb64_32(&p[3])?);
        let body = match p[0].as_str() {
            "add" => {
                if p.len() < 10 { return None }
                let role = match p[5].as_str() { "full" => Role::Full, "limited" => Role::Limited, _ => return None };
                Body::Add { spki: unb64(&p[4])?, role, after: unlist(&p[6])?.into_iter().collect(), name: p[7].clone(), os: p[8].clone() }
            }
            "remove" => {
                if p.len() < 7 { return None }
                Body::Remove { targets: unlist(&p[4])?.into_iter().map(Key).collect(), keep: unlist(&p[5])?.into_iter().collect() }
            }
            _ => Body::Unknown,
        };
        Some(Statement { id, net, by, via, body, bytes, signature })
    }

    pub fn is_signed_by(&self, spki: &[u8]) -> bool {
        Key::of_spki(spki) == self.by && verify(spki, &[CONTEXT, &self.bytes].concat(), &self.signature)
    }

    /// The device a start or an add lets in, with its public key.
    pub fn entry(&self) -> Option<(Key, &[u8], Role)> {
        match &self.body {
            Body::Start { spki, .. } => Some((self.by, spki, Role::Full)),
            Body::Add { spki, role, .. } => Some((Key::of_spki(spki), spki, *role)),
            _ => None,
        }
    }
}
